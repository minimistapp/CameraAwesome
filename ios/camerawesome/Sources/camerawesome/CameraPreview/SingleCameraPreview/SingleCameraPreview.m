//
//  CameraPreview.m
//  camerawesome
//
//  Created by Dimitri Dessus on 23/07/2020.
//

#import "SingleCameraPreview.h"

#include <stdatomic.h>

// KVO context for observing the capture device's adjustingFocus/adjustingExposure
// flags (used to know when AF/AE have settled).
static void * const FocusStableContext = (void *)&FocusStableContext;

// KVO context for the always-on adjustingFocus watch that drives the adaptive
// macro window (MIN-4878). Deliberately separate from FocusStableContext,
// whose registration comes and goes with each -whenFocusStableWithTimeout:
// waiter — this one lives as long as the bound device.
static void * const CloseRangeFocusContext = (void *)&CloseRangeFocusContext;

/// How long continuous AF may hunt without settling before we treat the
/// subject as closer than the wide lens can focus and open the macro window
/// (MIN-4878). Long enough that an ordinary rack across the room doesn't trip
/// it, short enough that the user hasn't given up and moved on.
static const NSTimeInterval kCloseRangeFocusHuntSeconds = 1.0;

/// A settled lens at or below this -lensPosition has run out of near travel:
/// AF converged as close as the optics allow, which is what happens when the
/// subject sits inside the wide lens's minimum focus distance (MIN-4878).
/// 0.0 is the shortest focus distance the lens can reach, 1.0 the furthest.
static const float kCloseRangeLensNearLimit = 0.05f;

// KVO context for -activePrimaryConstituentDevice on a virtual multi-camera
// (MIN-6971): lets the macro window tell its own lens hop apart from the user
// moving on to another item, and logs every hop for the device pass.
static void * const ConstituentSwitchContext = (void *)&ConstituentSwitchContext;

/// How long after the close-range window opens — or after the device hops
/// constituent while it is open — a subject-area change is treated as the hop
/// itself rather than as the user reframing (MIN-6971). The hop swaps the lens
/// under the point of interest, which can look exactly like a scene change;
/// closing the window on it would restrict switching again straight away and
/// the lens could flip back and forth.
static const NSTimeInterval kCloseRangeHopSettleSeconds = 1.5;

/// Smallest gap between two lens re-evaluations we trigger ourselves
/// (MIN-7420). Each one makes AVFoundation wait for focus and exposure to
/// settle before it picks a lens, so firing faster than that only restarts the
/// wait.
static const NSTimeInterval kConstituentReevaluationMinInterval = 1.5;

/// Relative videoZoomFactor step used to trigger a lens re-evaluation
/// (MIN-7420). Under `.restricted` + `.videoZoomChanged`, *any* zoom change
/// lets the virtual device pick a fallback lens. 0.1% is far below what the
/// eye can see in the preview or a still.
static const CGFloat kConstituentReevaluationZoomStep = 0.001;

@interface SingleCameraPreview ()
/// Safely applies the analysis pixel format (optionally at a fixed
/// width/height) to the analysis data output — 32BGRA by default, or the
/// 420f/420v luma-friendly YUV formats when the stream requested nv21
/// (MIN-3084) — guarded so an unsupported pixel format / aspect never crashes
/// the camera (MIN-2667). See the implementation for details.
- (void)applyAnalysisPixelFormatWithWidth:(int32_t)width height:(int32_t)height;
/// Enables QR detection on the hardware metadata output when the connection
/// offers it (MIN-3077). See the implementation for the mid-configuration guard.
- (void)applyQrMetadataTypes;
/// Enables the analysis (video-data) connection only while it's consumed
/// (analysis stream on, or recording) — otherwise the idle session stops
/// producing dropped frames (MIN-3077). See the implementation.
- (void)updateAnalysisConnectionState;
/// Re-asserts smooth continuous autofocus (+ the MIN-3071 constituent-switching
/// restriction). Must run after every -activeFormat/preset change, which resets
/// focusMode to the format default — otherwise the scan preview loses AF
/// (MIN-3316). See the implementation.
- (void)applyContinuousAutoFocusPolicy;
/// Whether the bound device is a virtual multi-camera whose primary
/// constituent AVFoundation can switch on its own (MIN-4878).
- (BOOL)supportsConstituentSwitching;
/// Opens the macro window from the AF detector, taking the configuration lock
/// itself and re-running AF so the hop happens now (MIN-4878). On
/// _dispatchQueue.
- (void)openCloseRangeFocusWindowFromDetector;
/// KVO-driven: AF started or stopped adjusting. On _dispatchQueue (MIN-4878).
- (void)handleFocusActivityChange;
/// Whether the focus-driven hop to the ultra-wide (macro) constituent is
/// allowed right now — scan mode, or an open close-range window (MIN-4878).
- (BOOL)macroConstituentSwitchingAllowed;
/// Applies both consequences of the current macro decision — smooth AF and
/// the primary-constituent switching behaviour. Caller must already hold
/// -lockForConfiguration.
- (void)applyMacroFocusBiasLocked;
/// Opens/closes the close-range macro window (MIN-4878). Caller must already
/// hold -lockForConfiguration.
- (void)openCloseRangeFocusWindowLocked;
- (void)closeCloseRangeFocusWindowLocked;
/// Asks the virtual device to choose its lens again, now, by stepping the zoom
/// by an invisible amount (MIN-7420). Caller must already hold
/// -lockForConfiguration. On _dispatchQueue.
- (void)requestConstituentReevaluationLocked:(NSString *)reason;
/// The AF detector's way in: re-checks that a re-evaluation is still wanted,
/// takes the configuration lock and calls the method above (MIN-7420). On
/// _dispatchQueue.
- (void)requestConstituentReevaluationFromDetector:(NSString *)reason;
/// Re-arms the AF hunt check every kCloseRangeFocusHuntSeconds for as long as
/// the same hunt goes on (MIN-7420). On _dispatchQueue.
- (void)scheduleFocusHuntCheck:(CFAbsoluteTime)huntStartedAt;
/// Registers/removes the always-on adjustingFocus watch that decides when AF
/// has failed to converge (MIN-4878). Both run on _dispatchQueue.
- (void)setupCloseRangeFocusObservation;
- (void)teardownCloseRangeFocusObservation;
/// Re-latches the zoom bounds and re-applies the last requested zoom. Must run
/// after every -activeFormat/preset change, which resets videoZoomFactor to 1.0
/// — on a dual-wide/triple iPhone that is the ultra-wide ("0.5×"), so without
/// this an aspect-ratio switch silently drops the preview to ultra-wide. See
/// the implementation.
- (void)applyZoomPolicy;
@end

@implementation SingleCameraPreview {
  dispatch_queue_t _dispatchQueue;
  // Held around every change to the session format and the video data
  // output's videoSettings (MIN-7683): -setCameraPreset:,
  // -applyAnalysisPixelFormatWithWidth:height: and -setCaptureMode:'s
  // configuration block. They run on the platform thread and on
  // _dispatchQueue, and AVFoundation re-validates videoSettings whenever the
  // active format changes, so two of them at once over-released the settings
  // dictionary (EXC_BAD_ACCESS in setVideoSettings: / videoSettings /
  // _validateOutputSettingsDictionary:). A lock rather than the queue because
  // -setSensor: and -initCameraPreview: dispatch_sync onto that queue
  // themselves. Nothing that holds it waits on the queue, so it can't deadlock.
  NSObject *_videoOutputLock;
  // Whether Dart listens to the "camerawesome/qrcodes" channel (MIN-7792). The hardware code reader only decodes
  // while someone does: with no listener its metadata types are cleared, so a camera mode that wants no QR or barcode
  // scanning (Continuous capture) costs no decoding at all. Set on the main queue, read on _dispatchQueue.
  atomic_bool _codeReaderWanted;
  // Blocks waiting for focus/exposure to settle, plus whether we currently hold
  // KVO registrations on _captureDevice. Mutated only on _dispatchQueue.
  NSMutableArray<void (^)(void)> *_focusStableCompletions;
  BOOL _observingFocusStable;
  // Zoom bounds latched at device-bind time. Reported to Dart in *Apple-style
  // display ratios* (wide lens = 1.0×, ultra-wide = 0.5×) — the same numbers
  // the native Camera app shows. See -cacheDeviceZoomBounds for the
  // videoZoomFactor → display-ratio conversion: on a virtual dual-wide /
  // triple device videoZoomFactor=1.0 is the ultra-wide constituent (Apple
  // UI "0.5×"), so we multiply by ~0.5 (the FOV ratio of wide-to-ultrawide)
  // before exposing the range.
  CGFloat _cachedMinZoom;
  CGFloat _cachedMaxZoom;
  // Multiplier applied to native videoZoomFactor to get the display ratio.
  // 1.0 for a single-sensor device or a virtual device whose widest
  // constituent is the wide-angle; ~0.5 when the ultra-wide is the widest
  // constituent (dual-wide / triple).
  CGFloat _displayRatioConversion;
  // Last zoom Dart asked for, in display ratios. Every -activeFormat/preset
  // change resets the device's videoZoomFactor to 1.0 (the ultra-wide on a
  // dual-wide/triple device), so -setCameraPreset: re-applies this via
  // -applyZoomPolicy instead of leaving the session at whatever floor the new
  // format lands on.
  CGFloat _requestedDisplayZoom;
  // Connection feeding the native AVCaptureVideoPreviewLayer (MIN-2406). The
  // session adds inputs/outputs with -addOutputWithNoConnections, so the
  // preview layer never auto-connects — we wire it explicitly and rebuild it
  // on every sensor switch (initCameraPreview:), parallel to _captureConnection.
  AVCaptureConnection *_previewConnection;
  // Preview colour filter (MIN-3655): CIColorMatrix pipeline rendering
  // filtered frames into _filteredPreviewLayer, which the platform view
  // composites over the untouched preview layer. All nil/inactive unless a
  // non-identity matrix is set. _filterCIContext is sRGB-pinned so the tint
  // matches Flutter's ColorFiltered and the capture bakes.
  CIFilter *_previewColorFilter;
  CIContext *_filterCIContext;
  CVPixelBufferPoolRef _filteredPixelBufferPool;
  size_t _filteredPoolWidth;
  size_t _filteredPoolHeight;
  CMVideoFormatDescriptionRef _filteredFormatDescription;
  // Hardware QR reader (MIN-3077). AVFoundation's ISP-accelerated
  // machine-readable-code detector, added alongside the photo output in
  // initCameraPreview: and torn down / recreated on every sensor switch. Lets
  // us scan QR codes without running the CPU image-analysis stream.
  AVCaptureMetadataOutput *_metadataOutput;
  // Whether the last metadata event carried a retail barcode / a QR code, so
  // the frame that loses them can tell Dart once (an empty list) instead of on
  // every frame. Main queue only.
  BOOL _barcodesVisible;
  BOOL _qrCodesVisible;
  // While recording, the analysis output must deliver 32BGRA regardless of the
  // requested analysis format: VideoController appends these same buffers
  // through an AVAssetWriterInputPixelBufferAdaptor pinned to 32BGRA, so a YUV
  // buffer would fail the writer (MIN-3084). Set for the duration of a
  // recording; the nv21 format is restored when recording stops.
  BOOL _forceBGRAAnalysisForRecording;
  // Whether Dart last asked the session to run (set in -start, cleared in
  // -stop). Gates the MIN-3440 session-death recovery so an auto-restart can
  // never resurrect a deliberately stopped session (dispose, screen closed).
  BOOL _shouldBeRunning;
  // Close-range scan bias (MIN-3475), set only by the field-scanner screens.
  // Flips applyContinuousAutoFocusPolicy from the MIN-3071 restricted
  // constituent switching to `.auto`, so a triple-camera device can do its
  // focus-driven hop to the ultra-wide/macro constituent — without it the
  // wide lens (min focus ~20cm on the Pros) can never sharpen a small code
  // held close, and the scanner sits permanently defocused.
  BOOL _closeRangeScanMode;
  // Long edge (px) the Dart analysis stream requested (MIN-3475); 0 means
  // "no request" and keeps applyAnalysisOutputDownscale's built-in 1024 cap.
  int32_t _requestedAnalysisLongEdge;
  CGFloat _freezeFrameWidth;
  // Photo/video switch still (MIN-4185): a pending request for a small blurred
  // copy of the next frame, answered — and cleared — on the capture queue.
  // The preview layer itself can't be snapshotted, so the frame comes from the
  // data output, which runs portrait like the preview.
  void (^_freezeFrameCompletion)(NSDictionary *_Nullable);
  CIContext *_freezeFrameContext;
  // Close-range macro window (MIN-4878). Opening it asks AVFoundation to
  // re-choose the lens, which is how it gets to the ultra-wide (macro)
  // constituent, and turns smooth AF off (MIN-7420; until then it switched to
  // `.auto`, which never hopped on device) — the capture
  // screen's equivalent of what _closeRangeScanMode gives the field scanners,
  // but scoped to the moments a close-up is actually being framed. Two things
  // open it: a tap-to-focus, and AF failing to converge (see
  // -handleFocusActivityChange). subjectAreaDidChange: closes it.
  //
  // Written on _dispatchQueue (tap-to-focus runs there since MIN-5520, as do
  // the KVO-driven detector and -subjectAreaDidChange:), but read by
  // -applyContinuousAutoFocusPolicy from whichever thread re-binds the format,
  // hence atomic.
  _Atomic(BOOL) _closeRangeFocusWindow;
  // Tap-to-focus state (MIN-6738). Bumped by every tap / long-press, so a
  // pending lock or a queued subject-area reset from an older one is dropped.
  // _tapPointActive: a plain tap's point is held (subject-area monitoring may
  // release it). _tapLockActive: a long-press AE/AF lock is pending or held,
  // which nothing but the next tap or a sensor switch releases. Written on
  // _dispatchQueue, read from the main thread too, hence atomic.
  _Atomic(NSUInteger) _tapGeneration;
  _Atomic(BOOL) _tapPointActive;
  _Atomic(BOOL) _tapLockActive;
  // Whether we hold the always-on adjustingFocus KVO registration, and when the
  // current uninterrupted AF hunt began (0 = not hunting). Both mutated only on
  // _dispatchQueue.
  BOOL _observingCloseRangeFocus;
  CFAbsoluteTime _focusHuntStartedAt;
  // Until when a subject-area change is taken to be the macro hop itself, not
  // a reframe (MIN-6971, kCloseRangeHopSettleSeconds). 0 = no grace. Only
  // touched on _dispatchQueue.
  CFAbsoluteTime _closeRangeSettleUntil;
  // Whether we hold the -activePrimaryConstituentDevice KVO registration
  // (MIN-6971). Only touched on _dispatchQueue.
  BOOL _observingConstituentSwitch;
  // When we last triggered a lens re-evaluation (MIN-7420), for
  // kConstituentReevaluationMinInterval. 0 = never. Only touched on
  // _dispatchQueue.
  CFAbsoluteTime _lastConstituentReevaluationAt;
  // A request that arrived inside that interval is retried once it ends,
  // instead of being dropped; this coalesces them into one retry. Only touched
  // on _dispatchQueue.
  BOOL _constituentReevaluationPending;
}

- (instancetype)initWithCameraSensor:(PigeonSensorPosition)sensor
                        videoOptions:(nullable CupertinoVideoOptions *)videoOptions
                    recordingQuality:(VideoRecordingQuality)recordingQuality
                        streamImages:(BOOL)streamImages
                   mirrorFrontCamera:(BOOL)mirrorFrontCamera
                enablePhysicalButton:(BOOL)enablePhysicalButton
                     aspectRatioMode:(AspectRatio)aspectRatioMode
                         captureMode:(CaptureModes)captureMode
                          completion:(nonnull void (^)(NSNumber * _Nullable, FlutterError * _Nullable))completion
                       dispatchQueue:(dispatch_queue_t)dispatchQueue {
  self = [super init];
  
  _completion = completion;
  _dispatchQueue = dispatchQueue;
  
  _previewTexture = [[CameraPreviewTexture alloc] init];
  
  _cameraSensorPosition = sensor;
  _aspectRatio = aspectRatioMode;
  // Matches -setZoom:'s "no zoom requested" snap: the wide lens, not the
  // device's zoom floor.
  _requestedDisplayZoom = 1.0;
  _mirrorFrontCamera = mirrorFrontCamera;
  _videoOptions = videoOptions;
  _recordingQuality = recordingQuality;
  
  // Creating capture session
  _captureSession = [[AVCaptureSession alloc] init];

  // Session-death recovery (MIN-3440): a running session can die out from
  // under the app — mediaserverd crashing (media services reset), a thermal
  // system-pressure shutdown, or another foreground app claiming the camera —
  // and AVFoundation reports it only through these notifications. Without
  // observers the native preview freezes on its last frame forever (turning
  // black on the next connection change) and only killing the app recovers.
  // Delivered on an arbitrary thread; handlers hop to _dispatchQueue.
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(sessionRuntimeError:)
                                               name:AVCaptureSessionRuntimeErrorNotification
                                             object:_captureSession];
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(sessionWasInterrupted:)
                                               name:AVCaptureSessionWasInterruptedNotification
                                             object:_captureSession];
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(sessionInterruptionEnded:)
                                               name:AVCaptureSessionInterruptionEndedNotification
                                             object:_captureSession];

  _videoOutputLock = [NSObject new];
  _captureVideoOutput = [AVCaptureVideoDataOutput new];
  // Default analysis format. Must be set explicitly BEFORE the baseline
  // pixel-format call below: the enum's zero value is yuv_420_888, so a
  // zero-initialized ivar would silently request YUV for every camera that
  // never calls setupImageAnalysisStream — i.e. all the MLKit QR screens,
  // which require 32BGRA on iOS (MIN-3084).
  _requestedAnalysisFormat = bgra8888;
  // Baseline analysis pixel format. -setVideoSettings: throws
  // NSInvalidArgumentException ("Unsupported pixel format type") if the format
  // is not currently in the output's availableVideoCVPixelFormatTypes, so
  // guard it and never let camera setup crash (MIN-2667).
  [self applyAnalysisPixelFormatWithWidth:0 height:0];
  [_captureVideoOutput setAlwaysDiscardsLateVideoFrames:YES];
  // Deliver frames on the serial capture queue, NOT the main queue (MIN-2747):
  // with the delegate on main, the analysis stream's per-frame BGRA copy +
  // event-channel serialization all ran on the UI thread. Every consumer is
  // queue-agnostic — ImageStreamController hops to the main queue itself for
  // the Flutter sink, and recording already swapped the delegate to this same
  // queue (see recordVideoAtPath).
  [_captureVideoOutput setSampleBufferDelegate:self queue:_dispatchQueue];
  [_captureSession addOutputWithNoConnections:_captureVideoOutput];
  
  [self initCameraPreview:sensor];
  
  [_captureConnection setAutomaticallyAdjustsVideoMirroring:NO];
  if (mirrorFrontCamera && [_captureConnection isVideoMirroringSupported]) {
    [_captureConnection setVideoMirrored:mirrorFrontCamera];
  }
  
  _captureMode = captureMode;
  
  // By default enable auto flash mode
  _flashMode = AVCaptureFlashModeOff;
  _torchMode = AVCaptureTorchModeOff;
  
  // Native preview layer (MIN-2406). Created WITHOUT an automatic connection —
  // the session uses -addInputWithNoConnections, so we form the preview
  // connection explicitly in -attachPreviewLayerConnection. videoGravity is
  // ResizeAspect to match the app's `previewFit: contain` (WYSIWYG, letterboxed)
  // so the Flutter overlays line up with getEffectivPreviewSize.
  _previewLayer = [[AVCaptureVideoPreviewLayer alloc] initWithSessionWithNoConnection:_captureSession];
  _previewLayer.videoGravity = AVLayerVideoGravityResizeAspect;
  [self attachPreviewLayerConnection];
  
  // Controllers init
  _videoController = [[VideoController alloc] init];
  _imageStreamController = [[ImageStreamController alloc] initWithStreamImages:streamImages];
  _motionController = [[MotionController alloc] init];
  _locationController = [[LocationController alloc] init];
  _physicalButtonController = [[PhysicalButtonController alloc] init];

  [_motionController startMotionDetection];

  // Keep the capture connection locked to portrait so the preview texture
  // never rotates with the device — mimics the native iOS Camera app.
  __weak typeof(self) weakSelf = self;
  _motionController.onOrientationChanged = ^(UIDeviceOrientation newOrientation) {
    if (weakSelf.captureConnection.isVideoOrientationSupported) {
      [weakSelf.captureConnection setVideoOrientation:AVCaptureVideoOrientationPortrait];
    }
  };

  if (enablePhysicalButton) {
    [_physicalButtonController startListening];
  }

  [self setBestPreviewQuality];

  // Don't feed the video-data output while nothing consumes it (MIN-3077).
  [self updateAnalysisConnectionState];

  return self;
}

- (void)setAspectRatio:(AspectRatio)ratio {
  // A pure crop setting: every ratio streams from the same 4:3 session
  // (-setCameraPreset:), and video sessions don't read the ratio at all, so the
  // running session is never touched — switching ratio no longer freezes the
  // preview, and the app's ratio push right after setup costs nothing. The
  // still is cropped to it at capture time (CameraPictureController).
  _aspectRatio = ratio;
}

/// Set image stream Flutter sink
- (void)setImageStreamEvent:(FlutterEventSink)imageStreamEventSink {
  if (_imageStreamController != nil) {
    [_imageStreamController setImageStreamEventSink:imageStreamEventSink];
  }
}

/// Set orientation stream Flutter sink
- (void)setOrientationEventSink:(FlutterEventSink)orientationEventSink {
  if (_motionController != nil) {
    [_motionController setOrientationEventSink:orientationEventSink];
  }
}

/// Set physical button Flutter sink
- (void)setPhysicalButtonEventSink:(FlutterEventSink)physicalButtonEventSink {
  if (_physicalButtonController != nil) {
    [_physicalButtonController setPhysicalButtonEventSink:physicalButtonEventSink];
  }
}

// TODO: move this to a QualityController
/// Assign the default preview qualities
- (void)setBestPreviewQuality {
  NSArray *qualities = [CameraQualities captureFormatsForDevice:_captureDevice];
  PreviewSize *firstPreviewSize = [qualities count] > 0 ? qualities.lastObject : [PreviewSize makeWithWidth:@3840 height:@2160];
  
  CGSize firstSize = CGSizeMake([firstPreviewSize.width floatValue], [firstPreviewSize.height floatValue]);
  [self setCameraPreset:firstSize];
}

/// Save exif preferences when taking picture
- (void)setExifPreferencesGPSLocation:(bool)gpsLocation completion:(void(^)(NSNumber *_Nullable, FlutterError *_Nullable))completion {
  _saveGPSLocation = gpsLocation;
  
  if (_saveGPSLocation) {
    [_locationController requestLocationAuthorizationOnGranted:^{
      completion(@(YES), nil);
    } declined:^{
      completion(@(NO), nil);
    }];
  } else {
    completion(@(YES), nil);
  }
}

/// Init camera preview with Front or Rear sensor
- (void)initCameraPreview:(PigeonSensorPosition)sensor {
  [self resetFocusStateForDeviceSwitch];
  [self bindCameraDevice:sensor];
}

- (void)resetFocusStateForDeviceSwitch {
  // Drop any focus-stable KVO registration on the outgoing device before we
  // reassign _captureDevice, and abandon pending waiters (a capture/lock in
  // flight is no longer valid across a sensor switch). Run synchronously on
  // _dispatchQueue so it can't race the KVO/timeout blocks that also mutate
  // this state. initCameraPreview is never itself called from _dispatchQueue,
  // so dispatch_sync cannot deadlock here.
  dispatch_sync(_dispatchQueue, ^{
    [self teardownFocusStableObservation];
    [self->_focusStableCompletions removeAllObjects];
    // The macro window belongs to the outgoing device (the front camera has no
    // constituents at all), so a sensor switch starts from restricted again
    // (MIN-4878).
    [self teardownCloseRangeFocusObservation];
    self->_closeRangeFocusWindow = NO;
    self->_focusHuntStartedAt = 0;
    self->_closeRangeSettleUntil = 0;
    self->_lastConstituentReevaluationAt = 0;
    // A retry already scheduled for the outgoing device checks the device
    // identity and drops itself; this only lets the new device schedule its own.
    self->_constituentReevaluationPending = NO;
  });
}

/// The device half of -initCameraPreview:. Never waits on _dispatchQueue, so
/// -setSensor: can run it under _videoOutputLock (MIN-7683).
- (void)bindCameraDevice:(PigeonSensorPosition)sensor {
  // Here we set a preset which wont crash the device before switching to front or back
  [_captureSession setSessionPreset:AVCaptureSessionPresetPhoto];

  NSError *error;
  _captureDevice = [AVCaptureDevice deviceWithUniqueID:[self selectAvailableCamera:sensor]];
  _captureVideoInput = [AVCaptureDeviceInput deviceInputWithDevice:_captureDevice error:&error];
  
  if (error != nil) {
    _completion(nil, [FlutterError errorWithCode:@"CANNOT_OPEN_CAMERA" message:@"can't attach device to input" details:[error localizedDescription]]);
    return;
  }
  
  // Create connection
  _captureConnection = [AVCaptureConnection connectionWithInputPorts:_captureVideoInput.ports
                                                              output:_captureVideoOutput];
  
  // TODO: works but deprecated...
  //  if ([_captureConnection isVideoMinFrameDurationSupported] && [_captureConnection isVideoMaxFrameDurationSupported]) {
  //    CMTime frameDuration = CMTimeMake(1, 12);
  //    [_captureConnection setVideoMinFrameDuration:frameDuration];
  //    [_captureConnection setVideoMaxFrameDuration:frameDuration];
  //  } else {
  //    NSLog(@"Failed to set frame duration");
  //  }
  
  // Attaching to session
  [_captureSession addInputWithNoConnections:_captureVideoInput];
  [_captureSession addConnection:_captureConnection];
  
  // Creating photo output
  _capturePhotoOutput = [AVCapturePhotoOutput new];
  // Pre-iOS-16 still-resolution ceiling. On iOS 16+ the ceiling is raised to the
  // active format's full sensor size per-format in -applyMaxPhotoDimensions
  // (MIN-3066); this flag stays as the fallback for older iOS.
  [_capturePhotoOutput setHighResolutionCaptureEnabled:YES];
  // Ceiling for the capture processing pipeline. Must be set before the
  // session starts running, and per-shot requests in takePictureAtPath must
  // not exceed it. Speed everywhere: no Deep-Fusion jetsam on constrained
  // iPads (MIN-3176) and no multi-frame bracket delaying the frame latch
  // (MIN-3080) — see -preferredPhotoQualityPrioritization.
  if (@available(iOS 13.0, *)) {
    _capturePhotoOutput.maxPhotoQualityPrioritization = [self preferredPhotoQualityPrioritization];
  }
  [_captureSession addOutput:_capturePhotoOutput];

  // Hardware QR reader (MIN-3077). Added like the photo output: the video input
  // above was added with -addInputWithNoConnections, but -addOutput: still forms
  // the metadata connection to the video port (the photo output relies on the
  // same auto-connection). Detection runs on AVFoundation's ISP-accelerated
  // machine-readable-code path — no per-frame CPU pixel work — so the app no
  // longer needs the image-analysis stream running just to scan QR codes.
  // Recreated on every sensor switch (torn down in setSensor: / dispose).
  _metadataOutput = [[AVCaptureMetadataOutput alloc] init];
  if ([_captureSession canAddOutput:_metadataOutput]) {
    [_captureSession addOutput:_metadataOutput];
    [_metadataOutput setMetadataObjectsDelegate:self queue:_dispatchQueue];
    [self applyQrMetadataTypes];
  } else {
    _metadataOutput = nil;
  }

  // Mirror the preview only on portrait mode
  [_captureConnection setAutomaticallyAdjustsVideoMirroring:NO];
  [_captureConnection setVideoMirrored:(_cameraSensorPosition == PigeonSensorPositionFront)];
  [_captureConnection setVideoOrientation:AVCaptureVideoOrientationPortrait];

  // Re-register subject-area change observer for the new device.
  // This fires when the scene changes significantly after a tap-to-focus lock,
  // allowing us to reset back to continuous AF so the next tap starts clean.
  [[NSNotificationCenter defaultCenter] removeObserver:self
      name:AVCaptureDeviceSubjectAreaDidChangeNotification
    object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self
      selector:@selector(subjectAreaDidChange:)
          name:AVCaptureDeviceSubjectAreaDidChangeNotification
        object:_captureDevice];

  // Default the live preview to smooth continuous autofocus. Setting
  // -activeFormat later (in -setCameraPreset) resets focusMode to the format
  // default, so this policy must be re-applied after every format/preset change
  // — otherwise the scan preview can't focus on a QR/barcode (MIN-3316).
  [self applyContinuousAutoFocusPolicy];

  // Watch AF on the new device so a hunt that never converges can open the
  // macro window (MIN-4878). Async: nothing below depends on it, and the
  // registration only has to be in place before the user frames something.
  dispatch_async(_dispatchQueue, ^{
    [self setupCloseRangeFocusObservation];
  });

  [self cacheDeviceZoomBounds];

  // Rebuild the native preview-layer connection for the (possibly new) input.
  // On the very first call _previewLayer doesn't exist yet (it's created right
  // after, in initWithCameraSensor:) so this is a no-op then; on a sensor
  // switch it reconnects the layer to the new device's video port.
  [self attachPreviewLayerConnection];
}

#pragma mark - QR + barcode metadata delegate (MIN-3077)

/// 1D symbologies the hardware reader reports alongside QR: the retail codes,
/// for the live barcode highlight — UPC-A has no type of its own on iOS:
/// AVFoundation reports it as EAN-13 with a leading zero — and Code 128, which
/// the app prints on its own security-box and storage-slot labels (MIN-6741).
/// Consumers tell the two apart by `format`.
static NSArray<AVMetadataObjectType> *CAMBarcodeMetadataTypes(void) {
  return @[
    AVMetadataObjectTypeEAN13Code, AVMetadataObjectTypeEAN8Code, AVMetadataObjectTypeUPCECode, AVMetadataObjectTypeCode128Code
  ];
}

static NSString *CAMBarcodeFormatName(AVMetadataObjectType type) {
  if ([type isEqualToString:AVMetadataObjectTypeQRCode]) return @"qr";
  if ([type isEqualToString:AVMetadataObjectTypeEAN13Code]) return @"ean13";
  if ([type isEqualToString:AVMetadataObjectTypeEAN8Code]) return @"ean8";
  if ([type isEqualToString:AVMetadataObjectTypeUPCECode]) return @"upce";
  if ([type isEqualToString:AVMetadataObjectTypeCode128Code]) return @"code128";
  return nil;
}

/// Enable QR + retail barcode detection on the metadata output, restricted to
/// the types the live connection offers. Guarded because
/// -setMetadataObjectTypes: throws if a type isn't in
/// availableMetadataObjectTypes, and that set can be transiently empty while a
/// sensor switch is mid-configuration — so this is also re-applied after the
/// commit in setSensor:.
- (void)applyQrMetadataTypes {
  if (_metadataOutput == nil) {
    return;
  }
  // Nobody listens: decode nothing (MIN-7792). An empty list is always accepted, whatever the connection offers.
  if (!atomic_load(&_codeReaderWanted)) {
    _metadataOutput.metadataObjectTypes = @[];
    return;
  }
  NSArray<AVMetadataObjectType> *available = _metadataOutput.availableMetadataObjectTypes;
  NSMutableArray<AVMetadataObjectType> *types = [NSMutableArray array];
  for (AVMetadataObjectType type in [@[ AVMetadataObjectTypeQRCode ] arrayByAddingObjectsFromArray:CAMBarcodeMetadataTypes()]) {
    if ([available containsObject:type]) {
      [types addObject:type];
    }
  }
  if (types.count > 0) {
    _metadataOutput.metadataObjectTypes = types;
  }
}

/// The "camerawesome/qrcodes" sink, set on the main queue when Dart starts or stops listening (MIN-7792). Turns the
/// hardware code reader on and off to match, on _dispatchQueue under _videoOutputLock like every other change to the
/// session's outputs (MIN-7683).
- (void)setQrCodeEventSink:(FlutterEventSink)qrCodeEventSink {
  _qrCodeEventSink = [qrCodeEventSink copy];
  BOOL wanted = qrCodeEventSink != nil;
  if (atomic_exchange(&_codeReaderWanted, wanted) == wanted) {
    return;
  }
  dispatch_async(_dispatchQueue, ^{
    @synchronized (self->_videoOutputLock) {
      [self applyQrMetadataTypes];
    }
  });
}

/// Delivered by the hardware machine-readable-code reader on _dispatchQueue.
/// Both kinds of event go to Dart over the "camerawesome/qrcodes" event channel:
///   - the first decoded QR string, as a plain `String` (the MIN-3077 contract);
///   - the codes the reader reported with their geometry, as a map with either
///     or both of `{"barcodes": [{value, format, corners}], "qrCodes": [...]}`:
///     retail barcodes (the metadata reader decodes at most one 1D code per
///     callback, TN2325) and every QR code in view (format `qr`, MIN-6670).
///     `corners` is a flat [x0, y0, x1, y1, …] list normalised to the preview
///     layer's bounds — i.e. to the on-screen preview rect, with the layer's
///     gravity, orientation and mirroring already applied. A key is only
///     present while its kind is in view, plus once with an empty list when a
///     callback reports none after some were visible — but the reader isn't
///     guaranteed to call back once a code leaves the frame, so consumers time
///     out a code that stops being reported (the app clears its highlight
///     after 400 ms). A consumer that reads only `barcodes` (or only the
///     strings) sees exactly what it did before the QR geometry was added.
/// The sink and the preview layer are only touched on the main thread, so hop
/// there before either.
- (void)captureOutput:(AVCaptureOutput *)output
    didOutputMetadataObjects:(NSArray<__kindof AVMetadataObject *> *)metadataObjects
              fromConnection:(AVCaptureConnection *)connection {
  // Only touch qrCodeEventSink on the main queue (it's set/cleared there): this
  // delegate runs on _dispatchQueue, so the sink nil-check lives inside the
  // main-queue block below, not here (CodeRabbit, MIN-3077).
  NSString *value = nil;
  NSMutableArray<AVMetadataMachineReadableCodeObject *> *barcodes = [NSMutableArray array];
  NSMutableArray<AVMetadataMachineReadableCodeObject *> *qrCodes = [NSMutableArray array];
  for (AVMetadataObject *object in metadataObjects) {
    if (![object isKindOfClass:[AVMetadataMachineReadableCodeObject class]]) {
      continue;
    }
    AVMetadataMachineReadableCodeObject *code = (AVMetadataMachineReadableCodeObject *)object;
    if (code.stringValue.length == 0) {
      continue;
    }
    if ([code.type isEqualToString:AVMetadataObjectTypeQRCode]) {
      if (value == nil) value = code.stringValue;
      [qrCodes addObject:code];
    } else if (CAMBarcodeFormatName(code.type) != nil) {
      [barcodes addObject:code];
    }
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    FlutterEventSink sink = self.qrCodeEventSink;
    if (sink == nil) {
      return;
    }
    if (value != nil) {
      sink(value);
    }
    NSMutableDictionary<NSString *, id> *event = [NSMutableDictionary dictionary];
    if (barcodes.count > 0 || self->_barcodesVisible) {
      self->_barcodesVisible = barcodes.count > 0;
      event[@"barcodes"] = [self barcodePayloads:barcodes];
    }
    if (qrCodes.count > 0 || self->_qrCodesVisible) {
      self->_qrCodesVisible = qrCodes.count > 0;
      event[@"qrCodes"] = [self barcodePayloads:qrCodes];
    }
    if (event.count > 0) {
      sink(event);
    }
  });
}

/// Map each code (retail barcode or QR) into preview-layer space and normalise
/// by the layer's bounds. Main thread only (reads the preview layer).
- (NSArray<NSDictionary *> *)barcodePayloads:(NSArray<AVMetadataMachineReadableCodeObject *> *)barcodes {
  CGSize size = _previewLayer != nil ? _previewLayer.bounds.size : CGSizeZero;
  if (size.width <= 0 || size.height <= 0) {
    return @[];
  }
  NSMutableArray<NSDictionary *> *payloads = [NSMutableArray arrayWithCapacity:barcodes.count];
  for (AVMetadataMachineReadableCodeObject *code in barcodes) {
    AVMetadataObject *transformed = [_previewLayer transformedMetadataObjectForMetadataObject:code];
    if (![transformed isKindOfClass:[AVMetadataMachineReadableCodeObject class]]) {
      continue;
    }
    NSArray *corners = ((AVMetadataMachineReadableCodeObject *)transformed).corners;
    NSMutableArray<NSNumber *> *flat = [NSMutableArray arrayWithCapacity:corners.count * 2];
    for (id corner in corners) {
      CGPoint point;
      if (!CGPointMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)corner, &point)) {
        continue;
      }
      [flat addObject:@(point.x / size.width)];
      [flat addObject:@(point.y / size.height)];
    }
    if (flat.count < 8) {
      // Corners aren't guaranteed to be four points (and a 1D code can come
      // back with none); anything short of a full quadrilateral falls back to
      // the bounds.
      CGRect r = transformed.bounds;
      [flat setArray:@[
        @(CGRectGetMinX(r) / size.width), @(CGRectGetMinY(r) / size.height),
        @(CGRectGetMaxX(r) / size.width), @(CGRectGetMinY(r) / size.height),
        @(CGRectGetMaxX(r) / size.width), @(CGRectGetMaxY(r) / size.height),
        @(CGRectGetMinX(r) / size.width), @(CGRectGetMaxY(r) / size.height),
      ]];
    }
    [payloads addObject:@{
      @"value" : code.stringValue,
      @"format" : CAMBarcodeFormatName(code.type),
      @"corners" : flat,
    }];
  }
  return payloads;
}

/// Wire (or rewire) the native AVCaptureVideoPreviewLayer to the current video
/// input port (MIN-2406). The session is built with -addInputWithNoConnections
/// / -addOutputWithNoConnections, so no preview connection is formed
/// automatically; we create one explicitly. Idempotent and safe to call on
/// every sensor switch — any stale connection is removed first (and is in any
/// case auto-removed by the session when its input is removed).
- (void)attachPreviewLayerConnection {
  if (_previewLayer == nil || _captureVideoInput == nil) {
    return;
  }

  if (_previewConnection != nil) {
    if ([_captureSession.connections containsObject:_previewConnection]) {
      [_captureSession removeConnection:_previewConnection];
    }
    _previewConnection = nil;
  }

  AVCaptureInputPort *videoPort = nil;
  for (AVCaptureInputPort *port in _captureVideoInput.ports) {
    if ([port.mediaType isEqual:AVMediaTypeVideo]) {
      videoPort = port;
      break;
    }
  }
  if (videoPort == nil) {
    return;
  }

  AVCaptureConnection *connection = [AVCaptureConnection connectionWithInputPort:videoPort
                                                              videoPreviewLayer:_previewLayer];
  if ([_captureSession canAddConnection:connection]) {
    [_captureSession addConnection:connection];
    _previewConnection = connection;

    // Lock the preview to portrait like the data-output connection so it never
    // reorients with the device — the overlay UI rotates in place instead
    // (MIN-2409 "rotate only the UI, not the view").
    if (connection.isVideoOrientationSupported) {
      connection.videoOrientation = AVCaptureVideoOrientationPortrait;
    }
    // Mirror the front-camera preview only when mirroring is enabled, and keep
    // it in sync with setMirrorFrontCamera: (which also updates this connection).
    if (connection.isVideoMirroringSupported) {
      connection.automaticallyAdjustsVideoMirroring = NO;
      connection.videoMirrored = (_cameraSensorPosition == PigeonSensorPositionFront) && _mirrorFrontCamera;
    }
  }
}

/// Latch the zoom range and the videoZoomFactor → display-ratio conversion
/// we'll report to Dart and clamp against inside setZoom:. Dart works
/// entirely in Apple-style display ratios (wide lens = 1.0×, ultra-wide =
/// 0.5×), matching what the native Camera app shows; the conversion lives
/// here so the rest of the codebase doesn't have to know which lens is the
/// virtual device's widest constituent.
- (void)cacheDeviceZoomBounds {
  if (_captureDevice == nil) {
    _displayRatioConversion = 1.0;
    _cachedMinZoom = 1.0;
    _cachedMaxZoom = 1.0;
    return;
  }

  _displayRatioConversion = [self computeDisplayRatioConversion];
  if (_displayRatioConversion <= 0) {
    _displayRatioConversion = 1.0;
  }

  CGFloat nativeMin = _captureDevice.minAvailableVideoZoomFactor;
  CGFloat nativeMax = _captureDevice.activeFormat.videoMaxZoomFactor;
  _cachedMinZoom = nativeMin * _displayRatioConversion;
  _cachedMaxZoom = nativeMax * _displayRatioConversion;
}

/// Conversion factor between Apple's UI labels and the device's
/// videoZoomFactor, derived from `virtualDeviceSwitchOverVideoZoomFactors`
/// — the same numbers Apple's Camera app uses for its chip labels. The
/// alternative of computing it from raw FOV is *physically* more accurate
/// (a wider ultra-wide should map to a smaller "0.5×"), but Apple
/// standardises the labeling to 0.5×/1×/etc. via the switchovers, so we
/// match that to keep the chip values consistent with native Camera.
///
/// On a single-sensor device — or a virtual device whose widest
/// constituent is already the wide-angle (BuiltInDualCamera = wide + tele)
/// — videoZoomFactor=1.0 IS the "1×" view and the conversion is 1.0. On
/// BuiltInDualWideCamera / BuiltInTripleCamera the widest constituent is
/// the ultra-wide, so videoZoomFactor=1.0 corresponds to Apple's "0.5×".
/// The vzf at which the device transitions INTO the wide constituent is
/// the first switchover value (2.0 on every iPhone we ship to), and the
/// conversion is therefore `1.0 / switchover`.
- (CGFloat)computeDisplayRatioConversion {
  if (@available(iOS 13.0, *)) {
    NSArray<AVCaptureDevice *> *constituents = _captureDevice.constituentDevices;
    if (constituents.count == 0) {
      return 1.0;
    }

    // `constituentDevices` is documented as ordered widest-to-narrowest FOV.
    // The wide-angle's index in that array tells us whether anything wider
    // (i.e. the ultra-wide) sits below videoZoomFactor=1.0.
    NSUInteger wideIndex = NSNotFound;
    for (NSUInteger i = 0; i < constituents.count; i++) {
      if ([constituents[i].deviceType isEqualToString:AVCaptureDeviceTypeBuiltInWideAngleCamera]) {
        wideIndex = i;
        break;
      }
    }
    if (wideIndex == NSNotFound || wideIndex == 0) {
      return 1.0;
    }

    NSArray<NSNumber *> *switchovers = _captureDevice.virtualDeviceSwitchOverVideoZoomFactors;
    if (wideIndex - 1 >= switchovers.count) {
      return 1.0;
    }
    CGFloat wideStartVzf = (CGFloat)[switchovers[wideIndex - 1] doubleValue];
    if (wideStartVzf <= 0) {
      return 1.0;
    }
    return (CGFloat)(1.0 / wideStartVzf);
  }
  return 1.0;
}

- (void)dealloc {
  // Direct (not dispatched): every block queued on _dispatchQueue retains self,
  // so if we're in dealloc none can be in-flight touching this state — and a
  // dispatch_sync here could deadlock if the final release happened on
  // _dispatchQueue. So tearing down inline is both race-free and safe.
  [self teardownFocusStableObservation];
  // Stop, don't start (MIN-2747): the upstream code called startMotionDetection
  // here, and the CMMotionManager handler strongly retains the MotionController
  // — so every camera teardown leaked a permanent 5 Hz device-motion (gyro)
  // subscription. Stopping releases the handler and breaks that retain cycle.
  [self.motionController stopMotionDetection];
  // Filtered-preview pipeline (MIN-3655): CF objects need manual release.
  if (_filteredPixelBufferPool != nil) {
    CVPixelBufferPoolRelease(_filteredPixelBufferPool);
  }
  if (_filteredFormatDescription != nil) {
    CFRelease(_filteredFormatDescription);
  }
}

/// Ceiling (sensor-native width, px) for the 4:3 preview device format.
///
/// MIN-2406 decouples the streams: the on-screen preview is the GPU-composited
/// AVCaptureVideoPreviewLayer (no CPU pixel buffers, and the iOS preview Texture
/// is no longer fed — see captureOutput:), while the analysis data output is
/// capped independently via -applyAnalysisOutputDownscale. The GPU layer renders
/// the session's active format, so a higher format = a sharper preview at no CPU
/// cost.
///
/// 1920 (~2.7MP, ≈1080p) is well above the old 1280 stopgap for a noticeably
/// sharper 4:3 preview, while staying bounded: even if a device ignores the
/// data-output downscale, the analysis stream tops out at this format size
/// rather than the full ~12MP sensor. Raise further (toward full sensor /
/// AVCaptureSessionPresetPhoto) only after confirming with Instruments that the
/// downscale holds the analysis buffers small on the target device.
static const int32_t kPreviewFourThreeMaxWidth = 1920;

/// Between two same-sized formats, prefer the lower-power variant: sensor-binned
/// readout first, then the lowest max frame rate. iOS lists several formats per
/// resolution (binned/unbinned, 30/60fps variants); picking by width alone can
/// land on a variant whose default rate doubles the sensor/ISP work for an
/// identical-looking stream (MIN-2747).
static BOOL SCPFormatIsLowerPower(AVCaptureDeviceFormat *a, AVCaptureDeviceFormat *b) {
  if (a.isVideoBinned != b.isVideoBinned) {
    return a.isVideoBinned;
  }
  double aMaxFps = a.videoSupportedFrameRateRanges.firstObject.maxFrameRate;
  double bMaxFps = b.videoSupportedFrameRateRanges.firstObject.maxFrameRate;
  return aMaxFps < bMaxFps;
}

/// YES when [format] is one of the 10-bit biplanar encodings ('x420'/'x422'/
/// 'x444' and their full-range 'xf..' twins).
///
/// These starve the analysis stream. An AVCaptureVideoDataOutput running on a
/// 10-bit active format does not offer 32BGRA in
/// -availableVideoCVPixelFormatTypes, so -applyAnalysisPixelFormatWithWidth
/// finds none of its candidates and leaves videoSettings untouched; the output
/// then delivers 10-bit buffers, which ImageStreamController drops as an
/// unsupported pixel format. Every frame is discarded before it reaches Dart, so
/// onImageForAnalysis never fires and MLKit sees nothing — the field scanners
/// (storage slot / security box / gift aid) can never decode a code, while the
/// capture screen is unaffected because iOS reads QR there via the hardware
/// AVCaptureMetadataOutput rather than the analysis stream (MIN-3475 follow-up).
///
/// Only devices whose best 4:3 format is 10-bit are affected, which is why this
/// reproduced on an iPhone 16 Pro and not across the fleet.
static BOOL SCPFormatIsTenBitBiPlanar(AVCaptureDeviceFormat *format) {
  switch (CMFormatDescriptionGetMediaSubType(format.formatDescription)) {
    case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
    case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
    case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
    case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
    case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
    case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
      return YES;
    default:
      return NO;
  }
}

/// The widest still photo the format can capture, in pixels. Full-sensor stills
/// come from formats whose photo pipeline reaches the sensor's native size;
/// binned / low-power streaming formats cap it well below (e.g. ~2016 wide).
/// iOS 16+ gives the definitive set via -supportedMaxPhotoDimensions (we take
/// the largest entry); older iOS uses the deprecated
/// -highResolutionStillImageDimensions. Used to pick a streaming format that can
/// still deliver a full-resolution photo (MIN-3066).
static int32_t SCPFormatMaxPhotoWidth(AVCaptureDeviceFormat *format) {
  if (@available(iOS 16.0, *)) {
    int32_t widest = 0;
    for (NSValue *value in format.supportedMaxPhotoDimensions) {
      CMVideoDimensions d = {0, 0};
      [value getValue:&d size:sizeof(d)];
      if (d.width > widest) {
        widest = d.width;
      }
    }
    if (widest > 0) {
      return widest;
    }
  }
  return format.highResolutionStillImageDimensions.width;
}

/// The 4:3 device format that drives the streaming preview + analysis. Ranked:
///   0. 8-bit encodings only (a hard filter, not a tiebreak) — a 10-bit format
///      silently starves the analysis stream, see [SCPFormatIsTenBitBiPlanar];
///      relaxed only when the device offers no 8-bit 4:3 format at all,
///   1. largest still-capture width — so the still isn't capped below the
///      sensor while this format is active (MIN-3066); binned/low-power formats
///      lose here because they can't reach full sensor,
///   2. largest video width up to [kPreviewFourThreeMaxWidth] for a sharp
///      preview layer,
///   3. lower-power variant among otherwise-equal formats (MIN-2747) — so the
///      thermal preference survives as a tiebreak, not a hard rule.
/// Video width stays capped at [kPreviewFourThreeMaxWidth] (streaming/analysis
/// memory + heat); only the still ceiling is raised — to ~12MP, not the sensor
/// max (MIN-3080) — via -applyMaxPhotoDimensions. Returns nil if the device
/// exposes no 4:3 format in range, in which case the caller falls back to the
/// 640x480 preset.
- (AVCaptureDeviceFormat *)bestStreamingFourThreeFormat {
  // 8-bit first: a 10-bit format silently kills the analysis stream
  // (SCPFormatIsTenBitBiPlanar). Fall back to allowing 10-bit only if the device
  // exposes no 8-bit 4:3 format in range — a sharp preview with broken analysis
  // still beats dropping to the 640x480 preset, and image analysis is optional
  // for most callers.
  AVCaptureDeviceFormat *best = [self bestStreamingFourThreeFormatExcludingTenBit:YES];
  if (best == nil) {
    best = [self bestStreamingFourThreeFormatExcludingTenBit:NO];
    if (best != nil) {
      NSLog(@"bestStreamingFourThreeFormat: no 8-bit 4:3 format available, falling back to a 10-bit format — image analysis will not receive frames on this device");
    }
  }
  return best;
}

- (AVCaptureDeviceFormat *)bestStreamingFourThreeFormatExcludingTenBit:(BOOL)excludeTenBit {
  AVCaptureDeviceFormat *best = nil;
  int32_t bestVideoWidth = 0;
  int32_t bestStillWidth = 0;
  for (AVCaptureDeviceFormat *format in _captureDevice.formats) {
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
    if (dims.width * 3 != dims.height * 4) continue;                       // 4:3 only
    if (dims.width <= 640 || dims.width > kPreviewFourThreeMaxWidth) continue;
    if (excludeTenBit && SCPFormatIsTenBitBiPlanar(format)) continue;

    int32_t stillWidth = SCPFormatMaxPhotoWidth(format);
    BOOL better;
    if (best == nil) {
      better = YES;
    } else if (stillWidth != bestStillWidth) {
      better = stillWidth > bestStillWidth;
    } else if (dims.width != bestVideoWidth) {
      better = dims.width > bestVideoWidth;
    } else {
      better = SCPFormatIsLowerPower(format, best);
    }
    if (better) {
      best = format;
      bestVideoWidth = dims.width;
      bestStillWidth = stillWidth;
    }
  }
  return best;
}

static int32_t SCPGreatestCommonDivisor(int32_t a, int32_t b) {
  a = (a < 0) ? -a : a;
  b = (b < 0) ? -b : b;
  while (b != 0) {
    int32_t t = b;
    b = a % b;
    a = t;
  }
  return a == 0 ? 1 : a;
}

/// Cap the AVCaptureVideoDataOutput's delivered buffers — independent of the
/// (now higher-res) session format that feeds the preview layer (MIN-2406).
/// This is what keeps MLKit cheap and prevents the open/capture OOM: the GPU
/// preview can be full-sensor sharp while analysis frames stay small.
///
/// CRITICAL: -setVideoSettings: throws (NSInvalidArgumentException) unless the
/// width/height EXACTLY maintain the device's *current* activeFormat aspect
/// ratio. The requested capture ratio (_aspectRatio) is NOT a safe proxy — a
/// preset/format set can fail or lag, leaving the device on a different-aspect
/// format. So we read the real activeFormat, reduce its dimensions to lowest
/// terms, and emit an integer multiple of that ratio: the aspect then matches
/// by construction, whatever format is actually active. Sensor-native
/// (landscape) dims; the portrait capture connection rotates them on delivery,
/// as before. We only downscale (never upscale), so a format already smaller
/// than the target long edge (e.g. the 640x480 fallback) is left untouched.
/// Long edge of the data-output buffers in video mode: the 720p recording's.
static const int32_t kVideoBufferLongEdge = 1280;

- (void)applyAnalysisOutputDownscale {
  if (_captureVideoOutput == nil || _captureDevice == nil) {
    return;
  }
  AVCaptureDeviceFormat *format = _captureDevice.activeFormat;
  if (format == nil) {
    return;
  }
  CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
  if (dims.width <= 0 || dims.height <= 0) {
    return;
  }

  // Long-edge cap for the analysis buffers. 1024 for Android parity — the app
  // requests nv21 analysis frames at width 1024 there — so both platforms feed
  // the same-sized frames downstream (MIN-3056). A stream that asked for more
  // via setupImageAnalysisStream's width (small 1D barcodes need ~2x the
  // detail a QR does, MIN-3475) raises the cap; the active format is still
  // the hard ceiling since we only ever downscale.
  const int32_t kTargetLongEdge = 1024;
  int32_t targetLongEdge = _requestedAnalysisLongEdge > 0 ? _requestedAnalysisLongEdge : kTargetLongEdge;
  // In video mode these buffers ARE the recording (MIN-4185): never below the
  // 720p file's long edge, or the writer upscales a 1024-wide frame.
  if (_captureMode == Video) {
    targetLongEdge = MAX(targetLongEdge, kVideoBufferLongEdge);
  }
  int32_t g = SCPGreatestCommonDivisor(dims.width, dims.height);
  int32_t ratioW = dims.width / g;   // aspect in lowest terms
  int32_t ratioH = dims.height / g;
  int32_t longRatio = MAX(ratioW, ratioH);
  int32_t multiple = (longRatio > 0) ? (targetLongEdge / longRatio) : 0;
  int32_t scaledW = ratioW * multiple;
  int32_t scaledH = ratioH * multiple;

  BOOL willDownscale = multiple >= 1 && scaledW < dims.width && scaledH < dims.height;
  // Trace the downscale decision (requested vs delivered buffer size). Runs on
  // preset/format changes only, never per frame.
  NSLog(@"applyAnalysisOutputDownscale: long-edge cap %d, requested %dx%d, delivering %dx%d (active format %dx%d)",
        targetLongEdge, scaledW, scaledH,
        willDownscale ? scaledW : dims.width,
        willDownscale ? scaledH : dims.height,
        dims.width, dims.height);
  if (willDownscale) {
    // Exact-aspect downscale (scaledW:scaledH == dims.width:dims.height).
    [self applyAnalysisPixelFormatWithWidth:scaledW height:scaledH];
  } else {
    // Already small enough (or no clean multiple) — don't scale; the format
    // ceiling keeps memory bounded on its own.
    [self applyAnalysisPixelFormatWithWidth:0 height:0];
  }
}

/// Max sustained capture rate for preview/streaming sessions. 30fps matches
/// the native Camera app's photo-mode preview rate and halves the sensor/ISP
/// duty cycle vs the 60fps default of many formats (MIN-2747, MIN-3098; a
/// 24fps trial felt choppier than native, so 30 is the floor we ship). Video
/// recording manages its own rate and is exempt (see applyFrameRateCap).
static const int32_t kStreamingMaxFps = 30;

/// Pin the capture frame rate whenever video recording isn't driving the
/// session (MIN-2747, MIN-3056). Setting activeFormat (the 4:3 InputPriority
/// path) — or a preset switch changing the format — resets
/// activeVideoMin/MaxFrameDuration to the format's defaults, and nothing
/// re-pinned them (VideoController only sets fps while recording), so the
/// sensor was free to run at the format's max rate. The cap used to apply only
/// while the analysis stream was enabled; it is now unconditional when not
/// recording, because a stopped analysis stream must not leave the session
/// uncapped (MIN-3056) — the preview keeps running either way. Capping the
/// *min* duration bounds the rate while leaving the max duration free, so
/// auto-exposure can still drop the rate in low light. Video recording manages
/// fps itself and must not be clamped here.
- (void)applyFrameRateCap {
  if (_captureDevice == nil) {
    return;
  }
  if (_captureMode == Video || _videoController.isRecording) {
    return;
  }
  AVFrameRateRange *range = _captureDevice.activeFormat.videoSupportedFrameRateRanges.firstObject;
  if (range == nil) {
    return;
  }
  // Clamp inside the format's supported range (a high-speed-only format can
  // have minFrameRate above the cap). When the format can't exceed the cap
  // anyway, reuse its own native minFrameDuration — frame durations must fall
  // exactly inside the supported range or AVFoundation throws.
  double cappedFps = MIN((double)kStreamingMaxFps, range.maxFrameRate);
  cappedFps = MAX(cappedFps, range.minFrameRate);
  CMTime minFrameDuration = (cappedFps >= range.maxFrameRate)
      ? range.minFrameDuration
      : CMTimeMake(1, (int32_t)cappedFps);
  NSError *error = nil;
  if (![_captureDevice lockForConfiguration:&error]) {
    NSLog(@"applyFrameRateCap: lockForConfiguration failed: %@", error.localizedDescription);
    return;
  }
  @try {
    _captureDevice.activeVideoMinFrameDuration = minFrameDuration;
  } @catch (NSException *exception) {
    // Same defensive stance as the analysis pixel-format set (MIN-2667): a
    // rejected duration must never crash camera setup — worst case we keep the
    // format's default rate.
    NSLog(@"applyFrameRateCap: rejected frame duration: %@", exception.reason);
  } @finally {
    [_captureDevice unlockForConfiguration];
  }
}

/// Video-HDR policy (MIN-3098). automaticallyAdjustsVideoHDREnabled defaults
/// to YES, so left alone the device may run video-HDR processing on the
/// preview stream — a cost the native Camera app doesn't pay in photo mode.
/// Turn it off whenever video recording isn't driving the session; restore the
/// system default (auto) for video so recordings keep HDR. Stills are
/// unaffected either way: photo HDR is owned by AVCapturePhotoOutput, not the
/// device's video-HDR flag. Must re-run after every activeFormat/preset change
/// (videoHDREnabled is only settable when the active format supports it) and
/// after a sensor switch (fresh device, fresh defaults).
- (void)applyVideoHDRPolicy {
  if (_captureDevice == nil) {
    return;
  }
  BOOL wantsAutoHDR = _captureMode == Video || _videoController.isRecording;
  NSError *error = nil;
  if (![_captureDevice lockForConfiguration:&error]) {
    NSLog(@"applyVideoHDRPolicy: lockForConfiguration failed: %@", error.localizedDescription);
    return;
  }
  @try {
    if (wantsAutoHDR) {
      _captureDevice.automaticallyAdjustsVideoHDREnabled = YES;
    } else if (_captureDevice.activeFormat.videoHDRSupported) {
      // Order matters: setting videoHDREnabled throws while the automatic
      // flag is YES.
      _captureDevice.automaticallyAdjustsVideoHDREnabled = NO;
      _captureDevice.videoHDREnabled = NO;
    }
  } @catch (NSException *exception) {
    // Same defensive stance as applyFrameRateCap (MIN-2667): a rejected HDR
    // flag must never crash camera setup.
    NSLog(@"applyVideoHDRPolicy: rejected: %@", exception.reason);
  } @finally {
    [_captureDevice unlockForConfiguration];
  }
}

/// Async variant of applyFrameRateCap for platform-thread callers (the pigeon
/// analysis handlers): hops onto the serial capture queue so the device lock
/// never runs on — and can never briefly block — the main thread.
- (void)applyFrameRateCapAsync {
  dispatch_async(_dispatchQueue, ^{
    [self applyFrameRateCap];
  });
}

/// Enable the analysis (video-data) connection only when something actually
/// consumes its frames — the Dart image-analysis stream or video recording
/// (MIN-3077). Otherwise the session keeps producing a full-rate stream of
/// downscaled BGRA buffers that the delegate immediately drops (see
/// -captureOutput:didOutputSampleBuffer:), which is pure ISP + memory-bandwidth
/// heat while the scanner just previews. The native Camera app has no such data
/// output; disabling the connection makes our idle session behave the same. The
/// preview layer has its own connection (_previewConnection) and is unaffected.
- (void)updateAnalysisConnectionState {
  // previewFilterActive (MIN-3655): while a colour filter is active the
  // filtered display layer consumes these frames, so the data output must
  // keep producing them even when neither analysis nor recording does.
  BOOL shouldFeed = _imageStreamController.streamImages || _videoController.isRecording || self.previewFilterActive ||
                    _freezeFrameCompletion != nil || _captureMode == Video;
  if (_captureConnection != nil && _captureConnection.isEnabled != shouldFeed) {
    _captureConnection.enabled = shouldFeed;
  }
}

/// MIN-3655: builds/tears down the filtered-preview pipeline. Main thread only
/// (pigeon delivers setFilterMatrix there); the render itself runs on the
/// capture queue.
- (void)setPreviewColorMatrix:(nullable NSArray<NSNumber *> *)matrix {
  if (matrix == nil || matrix.count != 20) {
    _previewColorFilter = nil;
    _previewFilterActive = NO;
    [_filteredPreviewLayer flushAndRemoveImage];
    _filteredPreviewLayer = nil;
    [self updateAnalysisConnectionState];
    return;
  }
  CIFilter *filter = [CIFilter filterWithName:@"CIColorMatrix"];
  [filter setValue:[CIVector vectorWithX:matrix[0].doubleValue Y:matrix[1].doubleValue Z:matrix[2].doubleValue W:matrix[3].doubleValue]
            forKey:@"inputRVector"];
  [filter setValue:[CIVector vectorWithX:matrix[5].doubleValue Y:matrix[6].doubleValue Z:matrix[7].doubleValue W:matrix[8].doubleValue]
            forKey:@"inputGVector"];
  [filter setValue:[CIVector vectorWithX:matrix[10].doubleValue Y:matrix[11].doubleValue Z:matrix[12].doubleValue W:matrix[13].doubleValue]
            forKey:@"inputBVector"];
  [filter setValue:[CIVector vectorWithX:matrix[15].doubleValue Y:matrix[16].doubleValue Z:matrix[17].doubleValue W:matrix[18].doubleValue]
            forKey:@"inputAVector"];
  // CoreImage works on normalized 0–1 components — the 0–255 offset column
  // becomes the bias vector ÷255 (same convention as the uvc_camera bake).
  [filter setValue:[CIVector vectorWithX:matrix[4].doubleValue / 255.0
                                       Y:matrix[9].doubleValue / 255.0
                                       Z:matrix[14].doubleValue / 255.0
                                       W:matrix[19].doubleValue / 255.0]
            forKey:@"inputBiasVector"];
  _previewColorFilter = filter;
  if (_filterCIContext == nil) {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    _filterCIContext = [CIContext contextWithOptions:@{kCIContextWorkingColorSpace : (__bridge id)srgb}];
    CGColorSpaceRelease(srgb);
  }
  if (_filteredPreviewLayer == nil) {
    _filteredPreviewLayer = [AVSampleBufferDisplayLayer layer];
    _filteredPreviewLayer.videoGravity = AVLayerVideoGravityResizeAspect;
  }
  _previewFilterActive = YES;
  [self updateAnalysisConnectionState];
}

/// Capture-queue half of the filtered preview (MIN-3655): filter the frame on
/// the GPU and enqueue it on the display layer. Every allocation is pooled or
/// cached; a dimension change (mode renegotiation) rebuilds the pool.
- (void)renderFilteredPreviewFrame:(CMSampleBufferRef)sampleBuffer {
  CIFilter *filter = _previewColorFilter;
  AVSampleBufferDisplayLayer *layer = _filteredPreviewLayer;
  if (filter == nil || layer == nil || !layer.readyForMoreMediaData) {
    return;
  }
  CVPixelBufferRef inputBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
  if (inputBuffer == nil) {
    return;
  }
  size_t width = CVPixelBufferGetWidth(inputBuffer);
  size_t height = CVPixelBufferGetHeight(inputBuffer);
  if (_filteredPixelBufferPool == nil || _filteredPoolWidth != width || _filteredPoolHeight != height) {
    if (_filteredPixelBufferPool != nil) {
      CVPixelBufferPoolRelease(_filteredPixelBufferPool);
      _filteredPixelBufferPool = nil;
    }
    if (_filteredFormatDescription != nil) {
      CFRelease(_filteredFormatDescription);
      _filteredFormatDescription = nil;
    }
    NSDictionary *poolAttributes = @{
      (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
      (id)kCVPixelBufferWidthKey : @(width),
      (id)kCVPixelBufferHeightKey : @(height),
      (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    if (CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, (__bridge CFDictionaryRef)poolAttributes, &_filteredPixelBufferPool) != kCVReturnSuccess) {
      return;
    }
    _filteredPoolWidth = width;
    _filteredPoolHeight = height;
  }
  CVPixelBufferRef outputBuffer = nil;
  if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _filteredPixelBufferPool, &outputBuffer) != kCVReturnSuccess || outputBuffer == nil) {
    return;
  }
  CIImage *source = [CIImage imageWithCVPixelBuffer:inputBuffer];
  [filter setValue:source forKey:kCIInputImageKey];
  // A non-zero bias extends the extent to infinity — crop back to the frame.
  CIImage *filtered = [filter.outputImage imageByCroppingToRect:source.extent];
  [filter setValue:nil forKey:kCIInputImageKey];
  if (filtered == nil) {
    CVPixelBufferRelease(outputBuffer);
    return;
  }
  [_filterCIContext render:filtered toCVPixelBuffer:outputBuffer];
  if (_filteredFormatDescription == nil &&
      CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, outputBuffer, &_filteredFormatDescription) != noErr) {
    CVPixelBufferRelease(outputBuffer);
    return;
  }
  CMSampleTimingInfo timing;
  timing.duration = CMSampleBufferGetDuration(sampleBuffer);
  timing.presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
  timing.decodeTimeStamp = kCMTimeInvalid;
  CMSampleBufferRef outputSample = nil;
  OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(
      kCFAllocatorDefault, outputBuffer, _filteredFormatDescription, &timing, &outputSample);
  CVPixelBufferRelease(outputBuffer);
  if (status != noErr || outputSample == nil) {
    return;
  }
  if (layer.status == AVQueuedSampleBufferRenderingStatusFailed) {
    [layer flush];
  }
  [layer enqueueSampleBuffer:outputSample];
  CFRelease(outputSample);
}

/// Applies the analysis pixel format to the analysis data output, optionally
/// pinned to [width]x[height] when both are > 0. The format is 32BGRA (the
/// MLKit requirement) unless the analysis stream requested nv21 (MIN-3084) —
/// then we prefer biplanar YUV so ImageStreamController can ship just the luma
/// (Y) plane to Dart: 420f (full-range, matches Android's nv21 luma) first,
/// 420v (video-range, slightly compressed luma — ArUco's adaptive threshold
/// tolerates it) as fallback, 32BGRA last. Recording overrides all of this back
/// to 32BGRA because the video writer consumes these same buffers
/// (_forceBGRAAnalysisForRecording).
///
/// Centralises the crash-safety that opening the QR scanner needs (MIN-2667):
/// -setVideoSettings: throws NSInvalidArgumentException if the pixel format is
/// not currently in the output's availableVideoCVPixelFormatTypes, or if the
/// width/height don't preserve the active format's exact aspect. In an
/// analysis-only / previewOnly session (no photo output) the session is driven
/// off an InputPriority forced activeFormat, and on some devices/iOS versions
/// a format is momentarily absent from availableVideoCVPixelFormatTypes at this
/// point in setup — setting it then threw and crashed the app on open.
///
/// So we: (a) pick the first candidate format that is actually offered and skip
/// entirely when none is — the output keeps whatever settings it already had;
/// and (b) guard every set, falling back from pixel-format+dimensions to
/// pixel-format-only, so a rejection degrades to "no downscale this pass"
/// (bounded by the format ceiling) instead of crashing.
- (void)applyAnalysisPixelFormatWithWidth:(int32_t)width height:(int32_t)height {
  @synchronized (_videoOutputLock) {
    [self applyAnalysisPixelFormatLockedWithWidth:width height:height];
  }
}

/// Body of -applyAnalysisPixelFormatWithWidth:height:; caller holds _videoOutputLock.
- (void)applyAnalysisPixelFormatLockedWithWidth:(int32_t)width height:(int32_t)height {
  if (_captureVideoOutput == nil) {
    return;
  }

  NSArray<NSNumber *> *candidates;
  if (_requestedAnalysisFormat == nv21 && !_forceBGRAAnalysisForRecording) {
    candidates = @[
      @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
      @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
      @(kCVPixelFormatType_32BGRA),
    ];
  } else {
    candidates = @[ @(kCVPixelFormatType_32BGRA) ];
  }

  NSNumber *chosen = nil;
  NSArray<NSNumber *> *available = _captureVideoOutput.availableVideoCVPixelFormatTypes;
  for (NSNumber *candidate in candidates) {
    if ([available containsObject:candidate]) {
      chosen = candidate;
      break;
    }
  }

  // Safety net for the case that killed the field scanners: the requested format
  // is not offered by this output (a 10-bit activeFormat offers no 32BGRA). The
  // old behaviour was to leave videoSettings untouched, so the output kept
  // delivering a format ImageStreamController must drop — analysis died with no
  // frames and no error. Instead, take ANY format the controller can actually
  // consume and let AVFoundation convert into it; that is what videoSettings is
  // for. The Dart side stays correct by construction because
  // ImageStreamController emits the dict shape matching the buffer it really
  // received, not the one that was requested.
  //
  // Deliberately not hand-decoding 10-bit luma here: the bit alignment of
  // Apple's 'x420'/'x422' planes is easy to get subtly wrong, and unverified
  // pixel math on a per-frame hot path is worse than letting AVFoundation do a
  // conversion it already implements. See [SCPFormatIsTenBitBiPlanar] for the
  // primary fix that keeps us off those formats in the first place.
  if (chosen == nil) {
    NSArray<NSNumber *> *consumable = @[
      @(kCVPixelFormatType_32BGRA),
      @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
      @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
    ];
    for (NSNumber *fallback in consumable) {
      if ([available containsObject:fallback]) {
        chosen = fallback;
        break;
      }
    }
    if (chosen != nil) {
      NSLog(@"applyAnalysisPixelFormat: requested format is not offered by this output (activeFormat is likely 10-bit); falling back to %@ so analysis keeps receiving frames", chosen);
    }
  }

  if (chosen == nil) {
    // Leaving videoSettings untouched means the output keeps delivering whatever
    // its active format defaults to, and ImageStreamController drops anything
    // that is not BGRA / 420f / 420v — i.e. analysis goes silently dead. This
    // used to be an unlogged early return, which is precisely why a 10-bit 4:3
    // format starving the field scanners went undiagnosed. Never silent again.
    // activeFormat is read defensively: this method only guards _captureVideoOutput
    // on entry, and CMFormatDescriptionGetMediaSubType(NULL) is not a safe call.
    CMFormatDescriptionRef activeDesc = _captureDevice.activeFormat.formatDescription;
    NSLog(@"applyAnalysisPixelFormat: none of the requested formats are offered by this output (available=%@, activeFormat subtype=%u) — analysis frames will be dropped",
          _captureVideoOutput.availableVideoCVPixelFormatTypes,
          activeDesc != NULL ? (unsigned int)CMFormatDescriptionGetMediaSubType(activeDesc) : 0);
    return;
  }
  if (candidates.count > 1 && ![chosen isEqualToNumber:candidates.firstObject]) {
    // The nv21 stream is running on a lesser format: 420v (video-range luma)
    // or, worst case, BGRA — the Dart side keeps working either way
    // (ImageStreamController emits the dict shape matching the actual buffer),
    // the ~4x payload win is just partially/fully lost on this device.
    NSLog(@"applyAnalysisPixelFormat: 420f unavailable, using %@ (MIN-3084)", chosen);
  }

  NSMutableDictionary *settings =
      [NSMutableDictionary dictionaryWithDictionary:_captureVideoOutput.videoSettings ?: @{}];
  settings[(NSString *)kCVPixelBufferPixelFormatTypeKey] = chosen;
  if (width > 0 && height > 0) {
    settings[(NSString *)kCVPixelBufferWidthKey] = @(width);
    settings[(NSString *)kCVPixelBufferHeightKey] = @(height);
  } else {
    [settings removeObjectForKey:(NSString *)kCVPixelBufferWidthKey];
    [settings removeObjectForKey:(NSString *)kCVPixelBufferHeightKey];
  }

  @try {
    _captureVideoOutput.videoSettings = settings;
  } @catch (NSException *exception) {
    // A width/height that doesn't match the active format's exact aspect is
    // rejected — retry pixel-format-only (still guarded) so we drop the
    // downscale rather than crash; the format ceiling keeps memory bounded.
    @try {
      _captureVideoOutput.videoSettings =
          @{(NSString *)kCVPixelBufferPixelFormatTypeKey : chosen};
    } @catch (NSException *inner) {
      // Leave videoSettings untouched; analysis frames stay at the format size.
      // Logged because "videoSettings was never applied" is the same failure
      // shape that silently killed the field scanners: the output keeps emitting
      // whatever its activeFormat defaults to, which ImageStreamController may
      // not be able to consume.
      NSLog(@"applyAnalysisPixelFormat: could not apply pixel format %@ (%@) — the output keeps its previous settings and analysis frames may be dropped",
            chosen, inner.reason);
    }
  }
}

/// Store the analysis format (MIN-3084) and long edge (MIN-3475) the Dart
/// stream requested and re-apply the output's pixel format + aspect-exact
/// downscale against the live activeFormat. Called from the plugin's
/// setupImageAnalysisStream handler; the ivars persist across sensor switches
/// (setSensor → setCameraPreset → applyAnalysisOutputDownscale re-applies them)
/// and reset naturally with the camera instance on reopen (Dart re-runs setup
/// then).
///
/// On _dispatchQueue (MIN-7934). The handler runs on the main thread right
/// after start(), whose -startRunning holds _videoOutputLock on the queue for as
/// long as the session takes to start; taking that lock here from the main
/// thread stalled the whole app (~8 s on some iPhones), and a screen left
/// during the stall was killed by the iOS watchdog. Queued, the change lands
/// once the session has started, like -setCaptureMode:'s.
- (void)updateRequestedAnalysisFormat:(InputAnalysisImageFormat)format width:(int)width {
  int32_t requestedLongEdge = width > 0 ? (int32_t)width : 0;
  dispatch_async(_dispatchQueue, ^{
    if (self->_requestedAnalysisFormat == format && self->_requestedAnalysisLongEdge == requestedLongEdge) {
      return;
    }
    // Under the lock, with the recording override: -recordVideoAtPath: arms it
    // from the format it read before this block ran, so a recording (or Video
    // mode) that started meanwhile must keep BGRA when nv21 lands, or the
    // BGRA-only forward guard drops its frames.
    @synchronized (self->_videoOutputLock) {
      self->_requestedAnalysisFormat = format;
      self->_requestedAnalysisLongEdge = requestedLongEdge;
      if (format == nv21 && (self->_captureMode == Video || self->_videoController.isRecording)) {
        self->_forceBGRAAnalysisForRecording = YES;
      }
      [self applyAnalysisOutputDownscale];
    }
  });
}

- (void)setCloseRangeScanMode:(BOOL)enabled {
  if (_closeRangeScanMode == enabled) {
    return;
  }
  _closeRangeScanMode = enabled;
  [self applyContinuousAutoFocusPolicy];
}

/// Undo the recording-time BGRA override (MIN-3084): restore the requested
/// nv21 (YUV) analysis format once the video writer no longer consumes the
/// data-output buffers. No-op for BGRA streams (the flag is only set for nv21).
- (void)clearForceBGRAAnalysisForRecording {
  // Video mode keeps it armed for the next recording (-setCaptureMode:).
  if (!_forceBGRAAnalysisForRecording || _captureMode == Video) {
    return;
  }
  _forceBGRAAnalysisForRecording = NO;
  [self applyAnalysisOutputDownscale];
}

/// Long-edge target for stills. ~12MP (4032px on a 4:3 sensor) — the classic
/// full-sensor size, and the resolution the native Camera app ships by default.
/// The ceiling used to be the *largest* supportedMaxPhotoDimensions, which on
/// 48MP sensors (iPhone 14 Pro+) selected the 8064-wide readout: every shot
/// then paid a per-capture sensor reconfiguration away from the small streaming
/// format plus a multi-frame fusion pass at 4x the pixels, latching the frame
/// ~1s after the tap — the MIN-3080 "photo is a different moment than the
/// preview" lag (and the MIN-3125 upload-weight blow-up). The app's own
/// pipeline compresses/downscales well below 48MP anyway, so the extra pixels
/// were pure cost.
static const int32_t kStillLongEdgeTarget = 4032;

/// Raise the still-capture ceiling for the format now active, decoupling photo
/// resolution from the (deliberately small) streaming/analysis format
/// (MIN-3066). While the scanner streams, the session runs on a
/// ≤ kPreviewFourThreeMaxWidth activeFormat; without this, AVCapturePhotoOutput
/// inherits that format's still ceiling (~2016×1512, → 1512² once 1:1-cropped)
/// instead of the sensor. iOS 16+ lets the photo output produce stills larger
/// than the video resolution via maxPhotoDimensions, and bestStreamingFourThree
/// Format already prefers a format that can reach the sensor. Among the active
/// format's supportedMaxPhotoDimensions we pick the *smallest* entry whose long
/// edge reaches kStillLongEdgeTarget — not the largest — so 48MP sensors still
/// deliver ~12MP stills without the per-shot high-res readout switch that
/// delays the frame latch (MIN-3080); if no entry reaches the target the
/// largest available wins. The value is one of supportedMaxPhotoDimensions, so
/// it is valid by construction, and must be re-applied on every activeFormat/
/// preset change. Pre-iOS-16 falls back to highResolutionCaptureEnabled/
/// highResolutionPhotoEnabled, set on the output and per shot elsewhere.
- (void)applyMaxPhotoDimensions {
  if (@available(iOS 16.0, *)) {
    if (_capturePhotoOutput == nil || _captureDevice == nil) {
      return;
    }
    AVCaptureDeviceFormat *format = _captureDevice.activeFormat;
    if (format == nil) {
      return;
    }
    CMVideoDimensions maxDims = {0, 0};     // largest seen — fallback
    CMVideoDimensions targetDims = {0, 0};  // smallest that reaches the target
    for (NSValue *value in format.supportedMaxPhotoDimensions) {
      CMVideoDimensions d = {0, 0};
      [value getValue:&d size:sizeof(d)];
      if ((int64_t)d.width * d.height > (int64_t)maxDims.width * maxDims.height) {
        maxDims = d;
      }
      if (MAX(d.width, d.height) >= kStillLongEdgeTarget &&
          (targetDims.width == 0 ||
           (int64_t)d.width * d.height < (int64_t)targetDims.width * targetDims.height)) {
        targetDims = d;
      }
    }
    if (targetDims.width > 0) {
      maxDims = targetDims;
    }
    if (maxDims.width <= 0 || maxDims.height <= 0) {
      return;
    }
    _capturePhotoOutput.maxPhotoDimensions = maxDims;

    CMVideoDimensions videoDims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
    NSLog(@"applyMaxPhotoDimensions: active format video %dx%d (binned=%@), still ceiling %dx%d (MIN-3066)",
          videoDims.width, videoDims.height, format.isVideoBinned ? @"YES" : @"NO",
          maxDims.width, maxDims.height);
  }
}

/// The computational-photography quality tier to request: `Speed` — a single
/// frame, no Smart HDR / Deep Fusion — on every device. `Balanced` fused
/// several frames per shot, which (a) jetsammed the capture session on 2–3 GB
/// iPads via its face-aware full-sensor memory spike (MIN-3176; cf. the 2 GB-
/// iPad jetsam guard in CameraPictureController's capture finalize, MIN-3057),
/// and (b) stretched the tap→frame-latch time as part of the MIN-3080 capture
/// lag: the multi-frame bracket exposes *after* the request, so the saved
/// photo showed a later moment than the preview at tap. The subject here is a
/// static item on a table in shop lighting — fusion buys little, and shutter
/// immediacy is the product requirement (cf. MIN-3094, which removed the
/// AF-settle wait for the same reason). This is both the per-shot request and
/// the output ceiling (initCameraPreview), kept in lockstep via this method.
- (AVCapturePhotoQualityPrioritization)preferredPhotoQualityPrioritization API_AVAILABLE(ios(13.0)) {
  return AVCapturePhotoQualityPrioritizationSpeed;
}

/// Set camera preview size
/// Re-assert the live-preview autofocus policy: smooth continuous autofocus,
/// plus the MIN-3071 primary-constituent switching restriction. Setting
/// -activeFormat (or a session preset) resets the device's focusMode to the
/// format default — so, like -applyVideoHDRPolicy and -applyFrameRateCap, this
/// must run again after every format/preset change. Without it the tuned
/// low-power preview format (MIN-3098) leaves the scan preview without continuous
/// AF, and it can't focus on a QR/barcode held close (MIN-3316).
- (void)applyContinuousAutoFocusPolicy {
  if (_captureDevice == nil) {
    return;
  }
  NSError *error = nil;
  if (![_captureDevice lockForConfiguration:&error]) {
    NSLog(@"applyContinuousAutoFocusPolicy: lockForConfiguration failed: %@", error.localizedDescription);
    return;
  }
  if ([_captureDevice isFocusModeSupported:AVCaptureFocusModeContinuousAutoFocus]) {
    [_captureDevice setFocusMode:AVCaptureFocusModeContinuousAutoFocus];
  }
  if ([_captureDevice isAutoFocusRangeRestrictionSupported]) {
    // Codes are always held near the device; keeping AF out of the far range
    // halves the hunt. Written in both directions so toggling scan mode off
    // actively clears the near-only bias — a camera that inherited the
    // plugin-stored request and later had it withdrawn must not stay stuck
    // near (CodeRabbit, PR #33). Tap-to-focus (focusOnPoint:) still applies
    // its per-tap IOSFocusSettings value on top afterwards.
    [_captureDevice setAutoFocusRangeRestriction:_closeRangeScanMode
                                                     ? AVCaptureAutoFocusRangeRestrictionNear
                                                     : AVCaptureAutoFocusRangeRestrictionNone];
  }

  [self applyMacroFocusBiasLocked];

  [_captureDevice unlockForConfiguration];
}

#pragma mark - Close-range macro window (MIN-4878)

/// Whether AVFoundation may currently do its focus-driven hop to the
/// ultra-wide (macro) constituent.
///
/// MIN-3071 turned that hop off wholesale because at a constant 1x zoom it
/// reads as an unexplained FOV jump mid-framing. The cost only became visible
/// later: on a triple-camera iPhone the wide constituent cannot focus closer
/// than ~20cm, so with the hop suppressed a close-up never sharpens at all —
/// the lens just hunts. MIN-3475 gave the field scanners an escape hatch;
/// MIN-4878 is the same problem on the capture screen, reported as "the camera
/// freezes when I try to take a close up". So the hop is allowed exactly when
/// it is the only way to focus: in scan mode, or inside a close-range window.
/// Since MIN-7420 the window no longer switches to `.auto`; it turns smooth AF
/// off and asks for a re-evaluation (see -applyMacroFocusBiasLocked).
- (BOOL)macroConstituentSwitchingAllowed {
  return _closeRangeScanMode || _closeRangeFocusWindow;
}

- (BOOL)supportsConstituentSwitching {
  if (_captureDevice == nil) {
    return NO;
  }
  if (@available(iOS 15.0, *)) {
    // There is no -isPrimaryConstituentDeviceSwitchingBehaviorSupported; the
    // documented probe is the current behaviour reading back as unsupported,
    // and the setter throws NSInvalidArgumentException on a single-lens or
    // front camera (MIN-3071).
    return _captureDevice.activePrimaryConstituentDeviceSwitchingBehavior !=
           AVCapturePrimaryConstituentDeviceSwitchingBehaviorUnsupported;
  }
  return NO;
}

/// Everything that follows from "is a close-up being framed right now?", in
/// one place so opening and closing the window are exact inverses — the smooth
/// AF flag drifting out of step with the switching behaviour is otherwise very
/// easy to write.
///
/// Smooth AF trades convergence speed for cinematic lens moves: right for the
/// capture preview, wrong for a scanner racing to sharpen a held-up code
/// (MIN-3475) and wrong for a close-up the user is holding still and waiting
/// on — the gradual racks are what make that wait read as a stall (MIN-4878).
///
/// Switching behaviour is MIN-3071's restriction: on a virtual multi-camera
/// back device the default `.auto` lets AVFoundation do a focus/exposure-driven
/// "fallback" switch — e.g. hop wide -> ultra-wide when continuous AF meets a
/// subject closer than the wide's minimum focus distance — a visible FOV jump
/// at a constant 1x zoom. `.restricted` keeps the explicit zoom presets
/// switching while suppressing fallbacks that nobody asked for.
///
/// The restricted conditions are `.videoZoomChanged` and `.focusModeChanged`
/// (MIN-7420). Each one is a one-off trigger: AVFoundation waits for focus and
/// exposure to settle, then picks the lens that can actually focus, and keeps
/// it until the next trigger. That is exactly why a 1x → 2x → 1x round trip
/// fixed a blurry close-up on device while the MIN-6971 `.auto` window did not.
/// So the capture screen asks for a re-evaluation at the moments a lens choice
/// is wanted, and the lens never moves in between:
///   * a tap-to-focus and -subjectAreaDidChange: both set focusMode, and the
///     second one lets the device go back to the wide lens for the next item;
///   * the close-range window and the AF detector call
///     -requestConstituentReevaluationLocked:, which steps the zoom.
/// Scan mode stays `.auto` (device-verified in MIN-3475): a scanner has no
/// framing to protect. `.auto` requires the conditions argument to be `.none`
/// (the API contract when not `.restricted`).
///
/// Caller must hold -lockForConfiguration.
- (void)applyMacroFocusBiasLocked {
  const BOOL closeRange = [self macroConstituentSwitchingAllowed];
  if ([_captureDevice isSmoothAutoFocusSupported]) {
    [_captureDevice setSmoothAutoFocusEnabled:closeRange ? NO : YES];
  }
  if (![self supportsConstituentSwitching]) {
    return;
  }
  if (@available(iOS 15.0, *)) {
    if (_closeRangeScanMode) {
      [_captureDevice
          setPrimaryConstituentDeviceSwitchingBehavior:AVCapturePrimaryConstituentDeviceSwitchingBehaviorAuto
                 restrictedSwitchingBehaviorConditions:AVCapturePrimaryConstituentDeviceRestrictedSwitchingBehaviorConditionNone];
    } else {
      [_captureDevice
          setPrimaryConstituentDeviceSwitchingBehavior:AVCapturePrimaryConstituentDeviceSwitchingBehaviorRestricted
                 restrictedSwitchingBehaviorConditions:AVCapturePrimaryConstituentDeviceRestrictedSwitchingBehaviorConditionVideoZoomChanged |
                                                       AVCapturePrimaryConstituentDeviceRestrictedSwitchingBehaviorConditionFocusModeChanged];
    }
  }
}

/// Lift the MIN-3071 restriction until the framing changes.
///
/// Subject-area monitoring is switched on here because it is the window's only
/// closer: -subjectAreaDidChange: fires when the scene at the point of interest
/// changes significantly — i.e. the user has moved on to another item — and
/// that is precisely when the FOV jump becomes unwanted again. A tap-to-focus
/// enables it anyway; a window opened by the AF detector has no tap behind it,
/// so without this the notification would never arrive and the restriction
/// would never come back.
///
/// Caller must hold -lockForConfiguration.
- (void)openCloseRangeFocusWindowLocked {
  if (_closeRangeFocusWindow || ![self supportsConstituentSwitching]) {
    return;
  }
  _closeRangeFocusWindow = YES;
  _closeRangeSettleUntil = CFAbsoluteTimeGetCurrent() + kCloseRangeHopSettleSeconds;
  [self applyMacroFocusBiasLocked];
  [_captureDevice setSubjectAreaChangeMonitoringEnabled:YES];
  NSLog(@"CamerAwesome: close-range focus window opened - macro hop allowed (MIN-4878)");
  [self requestConstituentReevaluationLocked:@"close-range window opened"];
}

/// Step the zoom by kConstituentReevaluationZoomStep so the virtual device
/// chooses its lens again (MIN-7420).
///
/// This is the user's 1x → 2x → 1x workaround done invisibly. Under
/// `.restricted` + `.videoZoomChanged` any zoom change, not only a crossing of
/// a switch-over factor, lets AVFoundation move to a fallback lens once focus
/// and exposure settle — the ultra-wide, whose macro focus is the only way to
/// sharpen something closer than the wide lens's minimum focus distance. The
/// zoom alternates between the requested factor and one step above it (below
/// at the top of the range), so repeated calls never drift; the next
/// -setZoom: or -applyZoomPolicy lands on the exact requested factor again.
///
/// Caller must hold -lockForConfiguration. On _dispatchQueue.
- (void)requestConstituentReevaluationLocked:(NSString *)reason {
  if (_captureDevice == nil || _closeRangeScanMode || ![self supportsConstituentSwitching]) {
    // Scan mode runs `.auto` and needs no trigger; a single-lens camera has
    // nothing to switch to.
    return;
  }
  if (_captureDevice.isRampingVideoZoom) {
    NSLog(@"CamerAwesome: lens re-evaluation (%@) skipped - zoom is ramping (MIN-7420)", reason);
    return;
  }
  const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  if (_lastConstituentReevaluationAt != 0 && now - _lastConstituentReevaluationAt < kConstituentReevaluationMinInterval) {
    // Too soon after the last one, but not unwanted: the earlier re-evaluation
    // may have run while the item was still further away, and with a still
    // subject no new AF event would come to ask again. Retry once the interval
    // ends; requests in between fold into that one retry.
    if (_constituentReevaluationPending) {
      NSLog(@"CamerAwesome: lens re-evaluation (%@) folded into the retry already scheduled (MIN-7420)", reason);
      return;
    }
    _constituentReevaluationPending = YES;
    const NSTimeInterval wait = kConstituentReevaluationMinInterval - (now - _lastConstituentReevaluationAt);
    NSLog(@"CamerAwesome: lens re-evaluation (%@) deferred %.2fs - one ran %.2fs ago (MIN-7420)", reason, wait,
          now - _lastConstituentReevaluationAt);
    AVCaptureDevice *device = _captureDevice;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), _dispatchQueue, ^{
      if (self->_captureDevice != device) {
        NSLog(@"CamerAwesome: deferred lens re-evaluation (%@) dropped - camera changed (MIN-7420)", reason);
        return;
      }
      self->_constituentReevaluationPending = NO;
      [self requestConstituentReevaluationFromDetector:[NSString stringWithFormat:@"deferred: %@", reason]];
    });
    return;
  }

  const CGFloat conversion = _displayRatioConversion > 0 ? _displayRatioConversion : 1.0;
  const CGFloat nativeMin = _captureDevice.minAvailableVideoZoomFactor;
  const CGFloat nativeMax = _captureDevice.activeFormat.videoMaxZoomFactor;
  const CGFloat requested = (_requestedDisplayZoom > 0 ? _requestedDisplayZoom : 1.0) / conversion;
  const CGFloat base = MAX(nativeMin, MIN(requested, nativeMax));
  CGFloat stepped = base * (1.0 + kConstituentReevaluationZoomStep);
  if (stepped > nativeMax) {
    stepped = base * (1.0 - kConstituentReevaluationZoomStep);
  }
  if (stepped < nativeMin) {
    NSLog(@"CamerAwesome: lens re-evaluation (%@) skipped - zoom range %.3f-%.3f has no room to step (MIN-7420)",
          reason, nativeMin, nativeMax);
    return;
  }
  const CGFloat current = _captureDevice.videoZoomFactor;
  const BOOL atBase = fabs(current - base) < base * kConstituentReevaluationZoomStep * 0.5;
  const CGFloat target = atBase ? stepped : base;

  @try {
    _captureDevice.videoZoomFactor = target;
  } @catch (NSException *exception) {
    // Same transient floor/ceiling race -setZoom: swallows. The lens just
    // isn't re-chosen this time; the next trigger tries again.
    NSLog(@"CamerAwesome: lens re-evaluation (%@) failed to step zoom %.4f -> %.4f: %@ (MIN-7420)", reason, current,
          target, exception.reason);
    return;
  }
  _lastConstituentReevaluationAt = now;
  if (@available(iOS 15.0, *)) {
    NSLog(@"CamerAwesome: lens re-evaluation requested (%@): zoom %.4f -> %.4f, lensPosition %.3f, primary %@ (MIN-7420)",
          reason, current, target, _captureDevice.lensPosition, _captureDevice.activePrimaryConstituentDevice.deviceType);
  }
}

/// Caller must hold -lockForConfiguration.
- (void)closeCloseRangeFocusWindowLocked {
  if (!_closeRangeFocusWindow) {
    return;
  }
  _closeRangeFocusWindow = NO;
  _focusHuntStartedAt = 0;
  _closeRangeSettleUntil = 0;
  [self applyMacroFocusBiasLocked];
  NSLog(@"CamerAwesome: close-range focus window closed - smooth AF back on (MIN-4878)");
}

/// Watch AF for the life of the bound device so we can tell a normal rack from
/// a subject the wide lens simply cannot reach. Only worth registering on a
/// device that has another constituent to hop to.
- (void)setupCloseRangeFocusObservation {
  if (_observingCloseRangeFocus || _captureDevice == nil || ![self supportsConstituentSwitching]) {
    return;
  }
  _observingCloseRangeFocus = YES;
  _focusHuntStartedAt = 0;
  [_captureDevice addObserver:self forKeyPath:@"adjustingFocus" options:0 context:CloseRangeFocusContext];
  if (@available(iOS 15.0, *)) {
    _observingConstituentSwitch = YES;
    [_captureDevice addObserver:self
                     forKeyPath:@"activePrimaryConstituentDevice"
                        options:0
                        context:ConstituentSwitchContext];
  }
}

/// Must run before _captureDevice is reassigned (sensor switch / dispose) so we
/// never removeObserver: from the wrong device.
- (void)teardownCloseRangeFocusObservation {
  if (!_observingCloseRangeFocus) {
    return;
  }
  _observingCloseRangeFocus = NO;
  _focusHuntStartedAt = 0;
  @try {
    [_captureDevice removeObserver:self forKeyPath:@"adjustingFocus" context:CloseRangeFocusContext];
  } @catch (NSException *exception) { /* already removed */ }
  if (_observingConstituentSwitch) {
    _observingConstituentSwitch = NO;
    @try {
      [_captureDevice removeObserver:self
                          forKeyPath:@"activePrimaryConstituentDevice"
                             context:ConstituentSwitchContext];
    } @catch (NSException *exception) { /* already removed */ }
  }
}

/// KVO-driven: the virtual device hopped to another physical lens. On
/// _dispatchQueue (MIN-6971). Logged unconditionally — the lens actually in use
/// is otherwise invisible from the preview — and, while the close-range window
/// is open, restarts the settle grace so the subject-area change the hop causes
/// doesn't close the window that allowed it.
- (void)handleConstituentSwitch {
  if (_captureDevice == nil) {
    return;
  }
  if (@available(iOS 15.0, *)) {
    AVCaptureDevice *active = _captureDevice.activePrimaryConstituentDevice;
    NSLog(@"CamerAwesome: primary constituent now %@ (zoom %.2f, macro window %@) (MIN-6971)",
          active.deviceType, _captureDevice.videoZoomFactor, _closeRangeFocusWindow ? @"open" : @"closed");
  }
  if (_closeRangeFocusWindow) {
    _closeRangeSettleUntil = CFAbsoluteTimeGetCurrent() + kCloseRangeHopSettleSeconds;
  }
}

/// The adaptive half of MIN-4878: notice that AF cannot get there and lift the
/// restriction, which is what the native Camera app effectively does when it
/// drops into macro on its own.
///
/// Two signals, because a too-close subject shows up as either:
///   * AF hunting for longer than kCloseRangeFocusHuntSeconds without settling
///     — the lens racking back and forth, never finding contrast; or
///   * AF settling with -lensPosition at the near limit — it converged as close
///     as the optics allow and the subject is still nearer than that.
- (void)handleFocusActivityChange {
  if (_captureDevice == nil || !_observingCloseRangeFocus || _closeRangeScanMode) {
    return;
  }
  if (_captureDevice.isAdjustingFocus) {
    if (_focusHuntStartedAt != 0) {
      return;  // already timing this hunt
    }
    _focusHuntStartedAt = CFAbsoluteTimeGetCurrent();
    [self scheduleFocusHuntCheck:_focusHuntStartedAt];
    return;
  }

  _focusHuntStartedAt = 0;
  const float lensPosition = _captureDevice.lensPosition;
  if (lensPosition > kCloseRangeLensNearLimit) {
    if (lensPosition <= kCloseRangeLensNearLimit * 3) {
      // Not a trigger, but the near-limit threshold has never been checked on a
      // device: this line shows how close to it a too-close subject settles.
      NSLog(@"CamerAwesome: AF settled near but above the macro threshold, lensPosition %.3f (MIN-7420)", lensPosition);
    }
    return;
  }
  if (!_closeRangeFocusWindow) {
    [self openCloseRangeFocusWindowFromDetector];
    return;
  }
  // The window is already open (a tap, or an earlier detector hit while the
  // item was still further away) and AF has settled at the near limit again:
  // the earlier re-evaluation ran before the item came this close. Ask again
  // (MIN-7420).
  [self requestConstituentReevaluationFromDetector:[NSString stringWithFormat:@"still at near limit %.3f", lensPosition]];
}

/// One tick of the AF hunt watch. Same hunt, still not landed after
/// kCloseRangeFocusHuntSeconds: nothing in the near range is going to sharpen
/// without the other lens, so open the window. Re-armed for as long as that
/// hunt goes on (MIN-7420): a restricted re-evaluation waits for focus to
/// settle, and a single trigger fired early in a long hunt could otherwise be
/// the last one — the settle branch only runs once AF stops adjusting.
/// Requests in between are rate-limited and coalesced by
/// -requestConstituentReevaluationLocked:.
- (void)scheduleFocusHuntCheck:(CFAbsoluteTime)huntStartedAt {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCloseRangeFocusHuntSeconds * NSEC_PER_SEC)),
                 _dispatchQueue, ^{
    if (self->_focusHuntStartedAt != huntStartedAt || !self->_captureDevice.isAdjustingFocus) {
      return;  // that hunt ended or the device changed; nothing left to watch
    }
    if (!self->_closeRangeFocusWindow) {
      [self openCloseRangeFocusWindowFromDetector];
    } else {
      [self requestConstituentReevaluationFromDetector:@"AF still hunting"];
    }
    [self scheduleFocusHuntCheck:huntStartedAt];
  });
}

- (void)requestConstituentReevaluationFromDetector:(NSString *)reason {
  if (_captureDevice == nil || _closeRangeScanMode || !_closeRangeFocusWindow) {
    // Scan mode runs `.auto`; a closed window means the user moved on (or a
    // deferred retry outlived the close-up it was for).
    NSLog(@"CamerAwesome: lens re-evaluation (%@) not needed - %@ (MIN-7420)", reason,
          _captureDevice == nil ? @"no camera" : (_closeRangeScanMode ? @"scan mode" : @"close-range window closed"));
    return;
  }
  // Re-check the focus state: by the time a deferred retry runs, AF may have
  // settled comfortably inside the wide lens's range.
  const float lensPosition = _captureDevice.lensPosition;
  if (!_captureDevice.isAdjustingFocus && lensPosition > kCloseRangeLensNearLimit) {
    NSLog(@"CamerAwesome: lens re-evaluation (%@) not needed - AF settled at lensPosition %.3f (MIN-7420)", reason,
          lensPosition);
    return;
  }
  // The ultra-wide already in use means the macro hop happened, or the user
  // picked 0.5x; either way there is no closer-focusing lens to move to.
  if (@available(iOS 15.0, *)) {
    AVCaptureDevice *active = _captureDevice.activePrimaryConstituentDevice;
    if ([active.deviceType isEqualToString:AVCaptureDeviceTypeBuiltInUltraWideCamera]) {
      return;
    }
  }
  NSError *lockError = nil;
  if (![_captureDevice lockForConfiguration:&lockError]) {
    NSLog(@"CamerAwesome: lens re-evaluation (%@) skipped - lockForConfiguration failed: %@ (MIN-7420)", reason,
          lockError.localizedDescription);
    return;
  }
  [self requestConstituentReevaluationLocked:reason];
  [_captureDevice unlockForConfiguration];
}

- (void)openCloseRangeFocusWindowFromDetector {
  if (_closeRangeFocusWindow) {
    return;
  }
  NSError *lockError = nil;
  if (![_captureDevice lockForConfiguration:&lockError]) {
    NSLog(@"openCloseRangeFocusWindowFromDetector: lockForConfiguration failed: %@", lockError.localizedDescription);
    return;
  }
  [self openCloseRangeFocusWindowLocked];
  // Re-issue continuous AF so the system re-evaluates the scene now that the
  // hop is permitted, instead of waiting for the next thing to move. Skipped
  // for a locked lens — a long-press AE/AF lock must stay pinned.
  if (_captureDevice.focusMode != AVCaptureFocusModeLocked &&
      [_captureDevice isFocusModeSupported:AVCaptureFocusModeContinuousAutoFocus]) {
    [_captureDevice setFocusMode:AVCaptureFocusModeContinuousAutoFocus];
  }
  [_captureDevice unlockForConfiguration];
}

- (void)setCameraPreset:(CGSize)currentPreviewSize {
  @synchronized (_videoOutputLock) {
    [self setCameraPresetLocked:currentPreviewSize];
  }
}

/// Body of -setCameraPreset:; caller holds _videoOutputLock (MIN-7683).
- (void)setCameraPresetLocked:(CGSize)currentPreviewSize {
  CGSize targetSize = currentPreviewSize;
  // Overrides for the streaming preview shape (see the streaming branch).
  // [forcedFormat] wins when set: it drives the session from a chosen 4:3
  // AVCaptureDeviceFormat — the only way to a 4:3 stream sharper than 640x480,
  // since iOS has no 4:3 HD preset. [forcedPreset] is the 640x480 fallback.
  NSString *forcedPreset = nil;
  AVCaptureDeviceFormat *forcedFormat = nil;

  // Determine the target size based on the current mode and settings
  if (_captureMode == Video || _videoController.isRecording) {
      // A video session streams the recording's own shape (MIN-4185): the
      // writer takes the data output's frames, so the session format IS the
      // video's aspect. 4:3 — chosen by the app for 4:3 screens, like the
      // tablets' native camera — rides the same ~1920x1440 4:3 format as photo
      // mode; 16:9 takes the 1080p preset. Either is ample for the 720p
      // recording; the device's best preset (4K on most) used to run here,
      // at near-recording heat for a 720p file.
      if (_aspectRatio == Ratio4_3) {
        forcedFormat = [self bestStreamingFourThreeFormat];
      }
      if (forcedFormat == nil) {
        forcedPreset = [_captureSession canSetSessionPreset:AVCaptureSessionPreset1920x1080] ? AVCaptureSessionPreset1920x1080
                                                                                              : AVCaptureSessionPreset1280x720;
      }
  } else {
      // Any live-preview session — streaming analysis or idle (MIN-3098). This
      // tuned branch used to apply only while the analysis stream ran; with the
      // stream off (the iOS prod default since MIN-3077 moved QR to the
      // hardware detector) init fell through to the largest device format →
      // the 4K preset: an unbinned 4K/30 sensor readout feeding a phone-sized
      // preview. That is near-recording sustained load, far above the native
      // Camera app's binned ~2MP photo-mode preview, and was the dominant idle
      // heat source. Idle now gets the exact streaming session config, so a
      // session that isn't recording always runs the low-power format. This
      // deliberately overrides explicit setPreviewSize requests for non-video
      // sessions — the session shape is owned by the aspect ratio + this
      // policy (the app never calls setPreviewSize).
      //
      // NOTE: this sizes the *preview + analysis* stream, NOT the still. Setting
      // an InputPriority activeFormat pins AVCapturePhotoOutput to that format's
      // still ceiling too — the earlier assumption that stills stayed full-sensor
      // "regardless" was wrong and shipped ~2016×1512 stills (→ 1512² at 1:1)
      // (MIN-3066). Two things now keep stills full-resolution independently of
      // this small streaming format: bestStreamingFourThreeFormat prefers a 4:3
      // format that can still reach the sensor, and -applyMaxPhotoDimensions
      // raises the photo output's maxPhotoDimensions to that format's max (iOS
      // 16+). Memory still matters here: the full-sensor Photo *preset*
      // OOM-crashes on open (~12MP frames to the preview + MLKit). iOS has no
      // 4:3 HD *preset* (only 640x480 / 352x288 / Photo), so for 4:3 we pick a
      // ~1280–1920-wide 4:3 device *format* (far lighter than the Photo preset)
      // and fall back to the 640x480 preset if none is exposed.
      //
      // Every capture ratio rides this one 4:3 session, like the native Camera
      // app's photo mode: the 4:3 frame is the full sensor, and 16:9 / 1:1 are
      // centred crops of it (CameraPictureController -cropRectForWidth:, and the
      // app's viewfinder). 1:1 moved here first (MIN-5997) — on the 16:9 preset
      // its square was cut from a frame already cropped top and bottom. 16:9
      // used to run the 1080p preset, so every 4:3 ↔ 16:9 tap swapped the
      // sensor readout mode under a running session: the preview froze or went
      // black while the capture graph rebuilt. The 16:9 band of a ~1920×1440
      // 4:3 format is ~1920×1080 — the same preview detail the preset gave —
      // and a 16:9 still is the same centred 4032×2268-style band either way.
      forcedFormat = [self bestStreamingFourThreeFormat];
      if (forcedFormat == nil) {
        forcedPreset = AVCaptureSessionPreset640x480;
      }
  }

  if (forcedFormat != nil) {
    // Drive the stream from a chosen 4:3 device format. InputPriority tells the
    // session to honour [activeFormat] rather than override it with a preset.
    if ([_captureSession canSetSessionPreset:AVCaptureSessionPresetInputPriority]) {
      [_captureSession setSessionPreset:AVCaptureSessionPresetInputPriority];
    }
    NSError *formatError = nil;
    if ([_captureDevice lockForConfiguration:&formatError]) {
      _captureDevice.activeFormat = forcedFormat;
      [_captureDevice unlockForConfiguration];
      _currentPreset = _captureSession.sessionPreset;
      CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(forcedFormat.formatDescription);
      _currentPreviewSize = CGSizeMake(dims.width, dims.height);
    } else {
      // Lock failed — don't leave the session on InputPriority with no format
      // applied; fall back to the 640x480 preset path below.
      forcedPreset = AVCaptureSessionPreset640x480;
      forcedFormat = nil;
    }
  }

  if (forcedFormat == nil) {
    NSString *presetSelected;
    if (forcedPreset != nil && [_captureSession canSetSessionPreset:forcedPreset]) {
      // A specific preset was requested (e.g. the 4:3 640x480 streaming fallback).
      presetSelected = forcedPreset;
    } else if (!CGSizeEqualToSize(CGSizeZero, targetSize)) {
      // Try to get the quality requested based on the determined target size
      presetSelected = [CameraQualities selectVideoCapturePreset:targetSize session:_captureSession device:_captureDevice];
    } else {
      // Compute the best quality supported by the camera device if targetSize is Zero
      presetSelected = [CameraQualities selectVideoCapturePreset:_captureSession device:_captureDevice];
    }

    // Check if the preset needs to be changed
    if (![_captureSession.sessionPreset isEqualToString:presetSelected]) {
      // It is safe to set the preset on a running session, and since this method
      // can be called inside a begin/commit configuration block, we must not stop
      // the session here.
      if ([_captureSession canSetSessionPreset:presetSelected]) {
        [_captureSession setSessionPreset:presetSelected];
        _currentPreset = presetSelected;
      }
    } else {
        _currentPreset = _captureSession.sessionPreset;
    }

    // Use the corrected method name
    _currentPreviewSize = [CameraQualities getSizeForPreset:_currentPreset];
  }

  [_videoController setPreviewSize:_currentPreviewSize];

  // Decouple analysis resolution from the (now higher-res) preview format:
  // cap the data output's buffers so MLKit + the offscreen texture stay light
  // and the session can't OOM on open/capture (MIN-2406).
  [self applyAnalysisOutputDownscale];

  // The format/preset change above reset the device's frame durations to the
  // format defaults — re-pin the rate cap (MIN-2747).
  [self applyFrameRateCap];

  // The active format bounds the still resolution too — raise the photo output's
  // ceiling to this format's full sensor size so stills aren't capped to the
  // small streaming/analysis format (MIN-3066).
  [self applyMaxPhotoDimensions];

  // HDR is a per-mode policy, not a per-format default — re-assert it after
  // the format/preset change (MIN-3098).
  [self applyVideoHDRPolicy];

  // Setting -activeFormat above reset focusMode to the format default — re-assert
  // smooth continuous autofocus so the preview keeps focusing (MIN-3316).
  [self applyContinuousAutoFocusPolicy];

  // ...and it reset videoZoomFactor to 1.0, which on a dual-wide/triple device
  // is the ultra-wide ("0.5×"). Re-apply the requested zoom last, against the
  // new format's bounds.
  [self applyZoomPolicy];
}

/// Restore the zoom the session was at before a format/preset change.
///
/// AVFoundation resets `videoZoomFactor` to 1.0 whenever `-activeFormat` or
/// the session preset changes. On a single-sensor iPhone that is harmless (1.0
/// is the wide lens), but on a BuiltInDualWide/Triple device videoZoomFactor
/// 1.0 is the *ultra-wide* constituent — Apple's "0.5×". So an aspect-ratio
/// switch (4:3 ⇄ 16:9, each with its own session config — MIN-3098) silently
/// yanked the preview out to ultra-wide while the Flutter chip row still read
/// 1×. Ratios now share one session, but sensor and capture-mode switches
/// still change the format.
///
/// The bounds have to be re-latched first: `videoMaxZoomFactor` is a property
/// of the *active format*, so the range cached at device-bind time no longer
/// describes the session after a format swap.
- (void)applyZoomPolicy {
  if (_captureDevice == nil) {
    return;
  }
  [self cacheDeviceZoomBounds];
  FlutterError *zoomError = nil;
  [self setZoom:(float)_requestedDisplayZoom error:&zoomError];
  if (zoomError != nil) {
    // Best-effort: the session is otherwise healthy, so log rather than fail
    // the format change. Without a line here a preview stuck at ultra-wide
    // after a ratio switch has no trace at all.
    NSLog(@"CamerAwesome: could not restore zoom %.2fx after format change: %@",
          _requestedDisplayZoom, zoomError.message);
  }
}

/// Get current video prewiew size
- (CGSize)getEffectivPreviewSize {
  return _currentPreviewSize;
}

// Max zoom in **Apple-style display ratios** (wide = 1×, ultra-wide = 0.5×).
// On iPhone 12 dual-wide this returns ~5.0, matching the native Camera app's
// top end; on a Pro triple it returns ~15.0 (further capped by Dart's UI).
- (CGFloat)getMaxZoom {
  return _cachedMaxZoom > 0 ? _cachedMaxZoom : 1.0;
}

// Min zoom in display ratios. 0.5 on dual-wide / triple (ultra-wide present),
// 1.0 on single-sensor or wide+tele devices. See -cacheDeviceZoomBounds.
- (CGFloat)getMinZoom {
  return _cachedMinZoom > 0 ? _cachedMinZoom : 1.0;
}

/// Dispose camera inputs & outputs
- (void)dispose {
  _shouldBeRunning = NO;
  [self.physicalButtonController stopListening];
  // Deterministic counterpart to the dealloc stop (MIN-2747) — dealloc timing
  // depends on the last reference, dispose is the plugin's explicit teardown.
  [self.motionController stopMotionDetection];
  // The teardown below is queued, so this session can still deliver frames
  // after the plugin has set up the next camera. Their acks would land on that
  // camera's pending-frame count; cut the sink here, on the main thread like
  // the frame hand-off that reads it (MIN-7934).
  [_imageStreamController setImageStreamEventSink:nil];
  // On _dispatchQueue so teardown can't race in-flight KVO/timeout blocks.
  //
  // The session itself is stopped and emptied in here too (MIN-7683). A camera
  // is often disposed within a second of its setup, while -setCaptureMode:'s
  // block is still reconfiguring the session on _dispatchQueue; stopping it and
  // removing its outputs from the platform thread at that moment crashed in
  // AVFoundation. Queued behind that block, the teardown sees a finished
  // configuration.
  //
  // Queued, not waited for (MIN-7934): the queue may still be inside the
  // session's -startRunning, which can take seconds, and a dispatch_sync here
  // held the main thread (and every Flutter frame) for all of it. Switching the
  // camera's mode quickly disposes a camera that is still starting each time.
  // Nothing after dispose needs the session gone: the next camera is a new
  // session on its own queue, and _shouldBeRunning (cleared above) keeps the
  // session-recovery observers from restarting this one.
  dispatch_async(_dispatchQueue, ^{
    [self teardownFocusStableObservation];
    [self->_focusStableCompletions removeAllObjects];
    [self teardownCloseRangeFocusObservation];

    [self stopSessionRunning];
    for (AVCaptureInput *input in [self->_captureSession inputs]) {
      [self->_captureSession removeInput:input];
    }
    for (AVCaptureOutput *output in [self->_captureSession outputs]) {
      [self->_captureSession removeOutput:output];
    }
    // This block may hold the last reference to the camera; release it on the
    // main thread, where its preview layer and controllers were made.
    dispatch_async(dispatch_get_main_queue(), ^{
      (void)self;
    });
  });
  // Drops the subject-area observation and the MIN-3440 session-health
  // observers in one go — self observes nothing else via NSNotificationCenter
  // (focus-stable tracking is KVO, torn down above).
  [[NSNotificationCenter defaultCenter] removeObserver:self];
}

/// Set preview size resolution
- (void)setPreviewSize:(CGSize)previewSize error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error {
  if (_videoController.isRecording) {
    *error = [FlutterError errorWithCode:@"PREVIEW_SIZE" message:@"impossible to change preview size, video already recording" details:@""];
    return;
  }
  BOOL sessionIsRunning = _captureSession.isRunning;
  if (sessionIsRunning) {
      [self stopSessionRunning];
  }
  [self setCameraPreset:previewSize];
  if (sessionIsRunning) {
    dispatch_async(_dispatchQueue, ^{
      [self startSessionRunning];
    });
  }
}

/// Session start/stop, under _videoOutputLock (MIN-7683). AVFoundation throws
/// NSGenericException when -startRunning / -stopRunning lands while another
/// thread is between -beginConfiguration and -commitConfiguration, and both
/// run on the platform thread and on _dispatchQueue. Every start and stop in
/// this class goes through these two.
- (void)startSessionRunning {
  @synchronized (_videoOutputLock) {
    [_captureSession startRunning];
  }
}

- (void)stopSessionRunning {
  @synchronized (_videoOutputLock) {
    [_captureSession stopRunning];
  }
}

/// Start camera preview
- (void)start {
  _shouldBeRunning = YES;
  dispatch_async(_dispatchQueue, ^{
    // Disposed or stopped before the queue got here (a quick mode switch):
    // starting it now would only hold the device against the next camera's
    // session for the seconds -startRunning takes (MIN-7934).
    if (!self->_shouldBeRunning) {
      NSLog(@"CamerAwesome: camera stopped before its session started, not starting it");
      return;
    }
    [self startSessionRunning];
  });
}

/// Stop camera preview
- (void)stop {
  _shouldBeRunning = NO;
  [self stopSessionRunning];
}

#pragma mark - Session-death recovery (MIN-3440)

/// The session stopped because of an error. AVErrorMediaServicesWereReset
/// (mediaserverd died) is the recoverable case Apple documents: the app must
/// call -startRunning itself or the preview stays frozen forever. Other codes
/// are only logged — blindly restarting can loop on unrecoverable errors
/// (hardware fault, camera access revoked).
- (void)sessionRuntimeError:(NSNotification *)notification {
  NSError *error = notification.userInfo[AVCaptureSessionErrorKey];
  NSLog(@"CamerAwesome: capture session runtime error: %@", error);
  if (error.code == AVErrorMediaServicesWereReset) {
    [self restartSessionIfNeeded];
  }
}

/// Interruption began. Log the reason (system pressure, camera claimed by
/// another foreground app, backgrounding, …) so field reports of a frozen
/// camera come with evidence in the device log.
- (void)sessionWasInterrupted:(NSNotification *)notification {
  NSNumber *reason = notification.userInfo[AVCaptureSessionInterruptionReasonKey];
  NSLog(@"CamerAwesome: capture session interrupted, reason %@", reason);
}

/// Interruption over. AVFoundation resumes the session by itself in the common
/// cases (backgrounding); the explicit restart covers the ones where it
/// doesn't, e.g. recovery after a system-pressure shutdown.
- (void)sessionInterruptionEnded:(NSNotification *)notification {
  NSLog(@"CamerAwesome: capture session interruption ended");
  [self restartSessionIfNeeded];
}

/// Restart the session on the session queue if Dart still expects it running.
/// -startRunning on an already-running session is a no-op, and _shouldBeRunning
/// is re-checked on _dispatchQueue so a concurrent -stop wins over a queued
/// recovery.
- (void)restartSessionIfNeeded {
  dispatch_async(_dispatchQueue, ^{
    if (!self->_shouldBeRunning || self->_captureSession.isRunning) {
      return;
    }
    NSLog(@"CamerAwesome: restarting capture session");
    [self startSessionRunning];
  });
}

/// Set sensor between Front & Rear camera
- (BOOL)takeTapMeteringForSensorSwitch {
  BOOL wasActive = _tapPointActive || _tapLockActive;
  _tapGeneration++;
  _tapPointActive = NO;
  _tapLockActive = NO;
  return wasActive;
}

- (void)setSensor:(PigeonSensor *)sensor {
  // Check if the session is running before changing the preset
  BOOL sessionIsRunning = _captureSession.isRunning;
  if (sessionIsRunning) {
      [self stopSessionRunning];
  }
  // The focus reset dispatch_syncs onto _dispatchQueue, so it runs before the
  // lock is taken. The reconfiguration below runs under _videoOutputLock, so it
  // can't overlap -setCaptureMode:'s on the queue (MIN-7683).
  [self resetFocusStateForDeviceSwitch];
  @synchronized (_videoOutputLock) {
    // First remove all input & output
    [_captureSession beginConfiguration];

    // Only remove camera channel but keep audio
    for (AVCaptureInput *input in [_captureSession inputs]) {
      for (AVCaptureInputPort *port in input.ports) {
        if ([[port mediaType] isEqual:AVMediaTypeVideo]) {
          [_captureSession removeInput:input];
          break;
        }
      }
    }
    // FIX: Changed from setAudioIsDisconnected to setVideoIsDisconnected.
    // VIDEO is what's being switched (brief gap while new camera initializes),
    // not audio. Setting the wrong flag caused audio timestamps to be offset
    // while video timestamps weren't compensated for the gap, causing desync.
    // The videoIsDisconnected flag triggers proper timestamp gap compensation
    // in VideoController.m's captureOutput method.
    [_videoController setVideoIsDisconnected:YES];

    [_captureSession removeOutput:_capturePhotoOutput];
    // Drop the QR metadata output too; initCameraPreview: recreates it for the
    // new device (MIN-3077).
    if (_metadataOutput != nil) {
      [_captureSession removeOutput:_metadataOutput];
      _metadataOutput = nil;
    }
    [_captureSession removeConnection:_captureConnection];
    // Drop the preview-layer connection too (it's tied to the outgoing input);
    // initCameraPreview: → attachPreviewLayerConnection rebuilds it for the new
    // device. Removing the video input above may already have auto-removed it, so
    // guard before removing.
    if (_previewConnection != nil && [_captureSession.connections containsObject:_previewConnection]) {
      [_captureSession removeConnection:_previewConnection];
    }
    _previewConnection = nil;

    _cameraSensorPosition = sensor.position;
    _captureDeviceId = sensor.deviceId;

    // Init the camera preview with the selected sensor (its focus reset ran above)
    [self bindCameraDevice:sensor.position];

    // Update VideoController with new capture device to re-apply custom FPS if recording
    // This fixes audio/video desync when switching cameras during recording with custom FPS
    [_videoController updateCaptureDevice:_captureDevice];

    [self setBestPreviewQuality];

    [_captureSession commitConfiguration];
    // Re-pin the fps cap after the commit: a preset set inside the
    // begin/commit block only takes effect now, and the format switch it
    // triggers resets the device's frame durations (MIN-2747).
    [self applyFrameRateCap];
    // Same for the HDR policy: the new device's activeFormat is only final after
    // the commit, and the in-block run saw the outgoing format (MIN-3098).
    [self applyVideoHDRPolicy];
    // Re-apply QR types after the commit too — availableMetadataObjectTypes can
    // be empty while the session is mid-configuration (MIN-3077).
    [self applyQrMetadataTypes];
    // The connection was rebuilt for the new device (defaults to enabled); gate
    // it on actual consumption again (MIN-3077).
    [self updateAnalysisConnectionState];
  }
  if (sessionIsRunning) {
    dispatch_async(_dispatchQueue, ^{
      [self startSessionRunning];
    });
  }
}

/// Set zoom level. `value` is the **Apple-style display ratio** the caller
/// wants (wide lens = 1.0×, ultra-wide = 0.5×, etc.) — the same numbers
/// the native Camera app shows. We translate to the device's native
/// `videoZoomFactor` via the latched conversion (see -cacheDeviceZoomBounds)
/// and clamp to the device's actual reachable range.
///
/// A non-positive `value` is treated as "no zoom requested" and snaps to
/// 1.0× (the wide lens). This preserves the legacy Dart-side default
/// (camerawesome seeds `SensorConfig.currentZoom = 0.0` and pushes it down
/// on every state transition); without the snap the absolute clamp would
/// land it on getMinZoom (0.5× on a dual-wide / triple), opening the
/// camera at ultra-wide instead of the normal wide view.
- (void)setZoom:(float)value error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error {
  CGFloat displayRatio = value > 0 ? (CGFloat)value : 1.0;
  // Remember the *display ratio*, not the native factor: the conversion and
  // the clamp bounds are both format-dependent, so -applyZoomPolicy has to
  // re-derive them against the new format rather than replay a stale
  // videoZoomFactor.
  _requestedDisplayZoom = displayRatio;
  CGFloat conversion = _displayRatioConversion > 0 ? _displayRatioConversion : 1.0;
  CGFloat nativeRequest = displayRatio / conversion;
  CGFloat nativeMin = _captureDevice.minAvailableVideoZoomFactor;
  CGFloat nativeMax = _captureDevice.activeFormat.videoMaxZoomFactor;
  CGFloat clamped = MAX(nativeMin, MIN(nativeRequest, nativeMax));

  NSError *zoomError;
  if ([_captureDevice lockForConfiguration:&zoomError]) {
    @try {
      _captureDevice.videoZoomFactor = clamped;
    } @catch (NSException *exception) {
      // AVFoundation raises NSInvalidArgumentException if a runtime constraint
      // (e.g. distortion correction toggling) momentarily tightens the floor
      // past our clamp. Swallow — the next setZoom: will retry against a
      // value the device accepts, and crashing the camera here would be
      // strictly worse than a single frame at the previous zoom.
    }
    [_captureDevice unlockForConfiguration];
  } else {
    *error = [FlutterError errorWithCode:@"ZOOM_NOT_SET" message:@"can't set the zoom value" details:[zoomError localizedDescription]];
  }
}

- (void)setBrightness:(NSNumber *)brightness error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error {
  NSError *brightnessError = nil;
  if ([_captureDevice lockForConfiguration:&brightnessError]) {
    // Keep an AE/AF lock (long-press) locked: the target bias still applies
    // in AVCaptureExposureModeLocked, like dragging the sun in the Camera app
    // while locked. Any other mode goes back to continuous metering. A lock
    // still settling (AutoExpose, pinned by its stability callback) is left
    // alone too, so the callback pins what the long-press metered. (MIN-6738)
    AVCaptureExposureMode exposureMode = AVCaptureExposureModeContinuousAutoExposure;
    if (!_tapLockActive &&
        _captureDevice.exposureMode != AVCaptureExposureModeLocked &&
        [_captureDevice isExposureModeSupported:exposureMode]) {
      [_captureDevice setExposureMode:exposureMode];
    }
    
    // Map the normalised [0,1] slider value onto a fixed, bounded EV window
    // centred on neutral (0.5 -> 0 EV) instead of spreading it across the
    // device's full [minExposureTargetBias, maxExposureTargetBias] (~+/-8 EV),
    // which is far too steep over the short slider track. This keeps fine
    // adjustment comfortable and gives iOS/Android parity: the same normalised
    // value yields the same EV compensation on both platforms. Keep
    // kBrightnessEvWindow in sync with the Android CameraAwesomeX.setCorrection
    // EV window. See MIN-2312.
    const CGFloat kBrightnessEvWindow = 2.0f; // +/- EV around neutral
    CGFloat targetEv = ([brightness floatValue] - 0.5f) * 2.0f * kBrightnessEvWindow;
    // Clamp to what the device actually supports.
    CGFloat exposureTargetBias = MAX(_captureDevice.minExposureTargetBias,
                                     MIN(_captureDevice.maxExposureTargetBias, targetEv));
    
    [_captureDevice setExposureTargetBias:exposureTargetBias completionHandler:nil];
    [_captureDevice unlockForConfiguration];
  } else {
    *error = [FlutterError errorWithCode:@"BRIGHTNESS_NOT_SET" message:@"can't set the brightness value" details:[brightnessError localizedDescription]];
  }
}

- (void)setMirrorFrontCamera:(bool)value error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error {
  _mirrorFrontCamera = value;

  if ([_captureConnection isVideoMirroringSupported]) {
      [_captureConnection setVideoMirrored:value];
  }

  // Keep the native preview layer's mirroring in sync (MIN-2406): the preview is
  // its own connection, so a toggle here must update it too, gated on the front
  // sensor so the back-camera preview is never mirrored.
  if (_previewConnection != nil && [_previewConnection isVideoMirroringSupported]) {
    [_previewConnection setVideoMirrored:(_cameraSensorPosition == PigeonSensorPositionFront) && value];
  }
}

/// Set flash mode
- (void)setFlashMode:(CameraFlashMode)flashMode error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error {
  if (![_captureDevice hasFlash]) {
    *error = [FlutterError errorWithCode:@"FLASH_UNSUPPORTED" message:@"flash is not supported on this device" details:@""];
    return;
  }
  
  if (_cameraSensorPosition == PigeonSensorPositionFront) {
    *error = [FlutterError errorWithCode:@"FLASH_UNSUPPORTED" message:@"can't set flash for portrait mode" details:@""];
    return;
  }
  
  NSError *lockError;
  [_captureDevice lockForConfiguration:&lockError];
  if (lockError != nil) {
    *error = [FlutterError errorWithCode:@"FLASH_ERROR" message:@"impossible to change configuration" details:@""];
    return;
  }
  
  switch (flashMode) {
    case None:
      _torchMode = AVCaptureTorchModeOff;
      _flashMode = AVCaptureFlashModeOff;
      break;
    case On:
      _torchMode = AVCaptureTorchModeOff;
      _flashMode = AVCaptureFlashModeOn;
      break;
    case Auto:
      _torchMode = AVCaptureTorchModeAuto;
      _flashMode = AVCaptureFlashModeAuto;
      break;
    case Always:
      _torchMode = AVCaptureTorchModeOn;
      _flashMode = AVCaptureFlashModeOn;
      break;
    default:
      _torchMode = AVCaptureTorchModeAuto;
      _flashMode = AVCaptureFlashModeAuto;
      break;
  }
  [_captureDevice setTorchMode:_torchMode];
  [_captureDevice unlockForConfiguration];
}

/// Map a tap on the preview to AVFoundation's focus/exposure point-of-interest
/// space.
///
/// The incoming [point] is normalised (0..1, origin top-left) over the preview
/// the user sees. We delegate to the preview layer's
/// `captureDevicePointOfInterestForPoint:`, which converts a layer point to the
/// sensor POI accounting for the connection's current `videoOrientation` (now
/// driven by the interface orientation, MIN-2437), the videoGravity and front
/// camera mirroring — so tap-to-focus stays correct in every orientation. Falls
/// back to the fixed portrait mapping (px, py) -> (py, 1 - px) if the layer
/// hasn't been laid out yet (its bounds would be zero). Must run on the main
/// thread (focusOnPoint: is invoked from the platform channel, which it is).
- (CGPoint)focusPointOfInterestForPreviewPoint:(CGPoint)point {
  CGSize layerSize = _previewLayer != nil ? _previewLayer.bounds.size : CGSizeZero;
  if (layerSize.width > 0 && layerSize.height > 0) {
    CGPoint layerPoint = CGPointMake(point.x * layerSize.width, point.y * layerSize.height);
    CGPoint poi = [_previewLayer captureDevicePointOfInterestForPoint:layerPoint];
    poi.x = MAX(0.0, MIN(1.0, poi.x));
    poi.y = MAX(0.0, MIN(1.0, poi.y));
    return poi;
  }

  CGFloat px = point.x;
  CGFloat py = point.y;
  if (_captureConnection != nil && _captureConnection.isVideoMirrored) {
    px = 1.0 - px;
  }
  CGPoint poi = CGPointMake(py, 1.0 - px);
  poi.x = MAX(0.0, MIN(1.0, poi.x));
  poi.y = MAX(0.0, MIN(1.0, poi.y));
  return poi;
}

/// Run `completion` once focus AND exposure have stopped adjusting, or after
/// `timeout` seconds — whichever comes first. If the device is already steady it
/// runs immediately. All bookkeeping happens on _dispatchQueue so the KVO
/// callback and the timeout fallback can't race each other.
- (void)whenFocusStableWithTimeout:(NSTimeInterval)timeout completion:(void (^)(void))completion {
  dispatch_async(_dispatchQueue, ^{
    if (self->_captureDevice == nil ||
        (!self->_captureDevice.isAdjustingFocus && !self->_captureDevice.isAdjustingExposure)) {
      completion();
      return;
    }

    if (self->_focusStableCompletions == nil) {
      self->_focusStableCompletions = [NSMutableArray array];
    }
    [self->_focusStableCompletions addObject:[completion copy]];

    if (!self->_observingFocusStable) {
      self->_observingFocusStable = YES;
      [self->_captureDevice addObserver:self forKeyPath:@"adjustingFocus" options:0 context:FocusStableContext];
      [self->_captureDevice addObserver:self forKeyPath:@"adjustingExposure" options:0 context:FocusStableContext];

      // Safety net: a low-contrast scene may never fully converge, so never
      // block the shutter (or a focus lock) indefinitely.
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)),
                     self->_dispatchQueue, ^{
        [self drainFocusStableCompletions];
      });
    }
  });
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey,id> *)change
                       context:(void *)context {
  if (context == ConstituentSwitchContext) {
    dispatch_async(_dispatchQueue, ^{
      [self handleConstituentSwitch];
    });
    return;
  }
  if (context == CloseRangeFocusContext) {
    // KVO fires on AVFoundation's internal thread; the macro-window state is
    // owned by _dispatchQueue (MIN-4878).
    dispatch_async(_dispatchQueue, ^{
      [self handleFocusActivityChange];
    });
    return;
  }
  if (context != FocusStableContext) {
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    return;
  }
  // KVO fires on AVFoundation's internal thread — hop onto our serial queue so
  // teardown and the timeout fallback are serialized.
  dispatch_async(_dispatchQueue, ^{
    if (self->_captureDevice == nil ||
        (!self->_captureDevice.isAdjustingFocus && !self->_captureDevice.isAdjustingExposure)) {
      [self drainFocusStableCompletions];
    }
  });
}

/// Remove the KVO registrations from the current _captureDevice, if any. Must be
/// called before _captureDevice is reassigned (sensor switch / dispose) so we
/// never removeObserver: from the wrong device.
- (void)teardownFocusStableObservation {
  if (!_observingFocusStable) return;
  _observingFocusStable = NO;
  @try {
    [_captureDevice removeObserver:self forKeyPath:@"adjustingFocus" context:FocusStableContext];
    [_captureDevice removeObserver:self forKeyPath:@"adjustingExposure" context:FocusStableContext];
  } @catch (NSException *exception) { /* already removed */ }
}

/// Tear down observation and fire every pending completion exactly once.
/// Idempotent: the KVO callback and the timeout fallback may both call it.
- (void)drainFocusStableCompletions {
  if (!_observingFocusStable && _focusStableCompletions.count == 0) {
    return;
  }
  [self teardownFocusStableObservation];

  NSArray<void (^)(void)> *pending = [_focusStableCompletions copy];
  [_focusStableCompletions removeAllObjects];
  for (void (^completion)(void) in pending) {
    completion();
  }
}

/// Trigger focus on device at the specific point of the preview.
///
/// Only the tap → point-of-interest conversion runs here, on the main thread
/// (it reads the preview layer). The device configuration — a lock plus up to
/// eight setters — hops to _dispatchQueue, as subjectAreaDidChange: already
/// does and as Apple's AVCam does on its session queue (MIN-5520). A close-up
/// that won't sharpen is exactly when people tap again and again, and with
/// Flutter's merged platform/UI thread that work used to sit on the thread
/// that also runs the app's UI. A failed lock is logged rather than returned:
/// Dart fires this without awaiting it.
- (void)focusOnPoint:(CGPoint)position preview:(CGSize)preview iosFocusSettings:(nullable IOSFocusSettings *)settings error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error {
  CGPoint poi = [self focusPointOfInterestForPreviewPoint:position];
  dispatch_async(_dispatchQueue, ^{
    [self applyFocusAtPointOfInterest:poi iosFocusSettings:settings];
  });
}

/// Device half of -focusOnPoint:. Runs on _dispatchQueue.
- (void)applyFocusAtPointOfInterest:(CGPoint)poi iosFocusSettings:(nullable IOSFocusSettings *)settings {
  NSError *lockError;
  if ([_captureDevice lockForConfiguration:&lockError]) {
    // Focus point
    if ([_captureDevice isFocusPointOfInterestSupported]) {
      [_captureDevice setFocusPointOfInterest:poi];
    }

    // Tap-to-focus IS the request to focus on that thing, so it is also the
    // moment to allow the macro hop that the MIN-3071 restriction otherwise
    // blocks: tapping something held close is the gesture people already reach
    // for when the preview won't sharpen, and scoping the lift to a tap keeps
    // the restriction — and its framing protection — everywhere else
    // (MIN-4878). Closed again by -subjectAreaDidChange:.
    [self openCloseRangeFocusWindowLocked];

    // Smooth (gradual) autofocus so continuous AF makes small corrections
    // instead of full lens racks — stops the visible "pumping" on re-taps and
    // matches the native Camera app. Deferred to the shared bias helper because
    // the tap above may have just opened the close-range window, which wants
    // the fast racks instead; on a device with nothing to hop to the window
    // never opened and this keeps the historical smooth-AF-on behaviour.
    [self applyMacroFocusBiasLocked];

    // Native tap-to-focus has two flavours, selected by IOSFocusSettings:
    //   lockFocus == YES  → one-shot AF + AE that we pin once it settles
    //                       (matches the native Camera app's long-press AE/AF lock).
    //   lockFocus == NO   → focus + meter at the point but stay continuous so
    //                       the lens keeps re-converging as the subject moves
    //                       closer, and the virtual (triple/dual) back camera
    //                       can switch to its ultra-wide/macro constituent. This
    //                       is the native single-tap behaviour and the only one
    //                       that focuses reliably on close-up / macro subjects —
    //                       a hard lock can freeze a still-soft frame (MIN-1556).
    BOOL lockFocus = settings != nil && [settings.lockFocus boolValue];
    BOOL setExposure = settings != nil && [settings.setExposurePoint boolValue];
    NSUInteger tapGeneration = ++_tapGeneration;
    _tapPointActive = !lockFocus;
    _tapLockActive = lockFocus;

    // Focus range restriction — apply BEFORE the focus mode so the AF scan
    // honours it from its first frame (matters most for the near/macro range).
    int rangeRestriction = settings != nil ? [settings.autoFocusRangeRestriction intValue] : 0;
    if ([_captureDevice isAutoFocusRangeRestrictionSupported]) {
      if (rangeRestriction == 1) {
        [_captureDevice setAutoFocusRangeRestriction:AVCaptureAutoFocusRangeRestrictionNear];
      } else if (rangeRestriction == 2) {
        [_captureDevice setAutoFocusRangeRestriction:AVCaptureAutoFocusRangeRestrictionFar];
      } else {
        [_captureDevice setAutoFocusRangeRestriction:AVCaptureAutoFocusRangeRestrictionNone];
      }
    }

    // Focus mode: one-shot lock vs continuous (native single tap)
    if (lockFocus && [_captureDevice isFocusModeSupported:AVCaptureFocusModeAutoFocus]) {
      [_captureDevice setFocusMode:AVCaptureFocusModeAutoFocus];
    } else if ([_captureDevice isFocusModeSupported:AVCaptureFocusModeContinuousAutoFocus]) {
      [_captureDevice setFocusMode:AVCaptureFocusModeContinuousAutoFocus];
    }

    // Exposure adjustment (only when requested). In the continuous case keep
    // metering at the point (ContinuousAutoExposure) instead of a one-shot
    // AutoExpose-then-lock, so brightness tracks the subject as focus changes.
    if (setExposure) {
      if ([_captureDevice isExposurePointOfInterestSupported]) {
        [_captureDevice setExposurePointOfInterest:poi];
      }
      if (lockFocus) {
        if ([_captureDevice isExposureModeSupported:AVCaptureExposureModeAutoExpose]) {
          [_captureDevice setExposureMode:AVCaptureExposureModeAutoExpose];
        }
      } else if ([_captureDevice isExposureModeSupported:AVCaptureExposureModeContinuousAutoExposure]) {
        [_captureDevice setExposureMode:AVCaptureExposureModeContinuousAutoExposure];
      }
    }

    // Subject-area change monitoring for a plain tap: when the scene at the
    // tapped point changes significantly, subjectAreaDidChange: resets us to
    // centered continuous AF/AE — matching the native Camera app, which drops
    // the focus square and returns to full-scene auto. The lock flavour is the
    // long-press AE/AF lock, which the Camera app holds through any scene
    // change until the next tap (MIN-6738), so it turns monitoring off.
    [_captureDevice setSubjectAreaChangeMonitoringEnabled:!lockFocus];

    [_captureDevice unlockForConfiguration];

    // Only the lock flavour pins the lens/exposure once the one-shot scan
    // settles. Continuous mode never pins, so it can never freeze a still-soft
    // (e.g. too-close macro) frame the way the old tap-to-lock did. The
    // subject-area observer flips a lock back to centered continuous AF when
    // the scene changes — matching native tap-to-focus.
    if (lockFocus) {
      [self whenFocusStableWithTimeout:1.0 completion:^{
        // A newer tap (or a sensor switch) took over while AF settled: don't
        // pin its focus and exposure with this lock.
        if (self->_tapGeneration != tapGeneration) {
          NSLog(@"CamerAwesome: AE/AF lock superseded before it settled - not pinned (MIN-6738)");
          return;
        }
        NSError *pinError;
        if ([self->_captureDevice lockForConfiguration:&pinError]) {
          if ([self->_captureDevice isFocusModeSupported:AVCaptureFocusModeLocked]) {
            [self->_captureDevice setFocusMode:AVCaptureFocusModeLocked];
          }
          if (setExposure && [self->_captureDevice isExposureModeSupported:AVCaptureExposureModeLocked]) {
            [self->_captureDevice setExposureMode:AVCaptureExposureModeLocked];
          }
          [self->_captureDevice unlockForConfiguration];
        }
      }];
    }
  } else {
    NSLog(@"focusOnPoint: lockForConfiguration failed: %@", lockError.localizedDescription);
  }
}

/// Called by AVFoundation when the scene changes significantly after a tap-to-focus
/// (enabled for both the continuous and the locked flavours).
/// Resets focus and exposure back to continuous auto at the center so the next
/// tap-to-focus starts from a clean state (matching native Camera app behaviour).
- (void)subjectAreaDidChange:(NSNotification *)notification {
  dispatch_async(_dispatchQueue, ^{
    // Inside the settle grace the "scene change" is the macro hop swapping the
    // lens under the point of interest, not the user moving on (MIN-6971).
    // Handling it would re-centre AF and close the window mid-close-up (and,
    // since MIN-7420, re-run the lens choice). Ignored entirely, so monitoring stays
    // on and the next genuine reframe still closes the window.
    if (self->_closeRangeFocusWindow && CFAbsoluteTimeGetCurrent() < self->_closeRangeSettleUntil) {
      NSLog(@"CamerAwesome: subject-area change inside the macro settle grace - ignored (MIN-6971)");
      return;
    }
    // Queued from a plain tap's monitoring, but a long-press lock has started
    // since: the lock holds through scene changes (MIN-6738).
    if (self->_tapLockActive) {
      NSLog(@"CamerAwesome: subject-area change while an AE/AF lock is held - ignored (MIN-6738)");
      return;
    }
    NSError *lockError;
    if ([self->_captureDevice lockForConfiguration:&lockError]) {
      // The device can report focus POI unsupported here (e.g. while the
      // session is re-establishing after an interruption such as a screen
      // lock); setting it unguarded throws NSInvalidArgumentException and
      // kills the app (MIN-2213). Guard like focusOnPoint: does.
      if ([self->_captureDevice isFocusPointOfInterestSupported]) {
        [self->_captureDevice setFocusPointOfInterest:CGPointMake(0.5, 0.5)];
      }
      if ([self->_captureDevice isFocusModeSupported:AVCaptureFocusModeContinuousAutoFocus]) {
        [self->_captureDevice setFocusMode:AVCaptureFocusModeContinuousAutoFocus];
      }
      if ([self->_captureDevice isExposurePointOfInterestSupported]) {
        [self->_captureDevice setExposurePointOfInterest:CGPointMake(0.5, 0.5)];
      }
      if ([self->_captureDevice isExposureModeSupported:AVCaptureExposureModeContinuousAutoExposure]) {
        [self->_captureDevice setExposureMode:AVCaptureExposureModeContinuousAutoExposure];
      }
      // The scene at the point of interest changed, so whatever close-up the
      // macro window was opened for is no longer being framed (MIN-4878).
      // Closing it brings smooth AF back. The lens itself is re-chosen by the
      // focusMode set above (`.focusModeChanged`, MIN-7420): the device goes
      // back to the wide lens once the next item is far enough away, instead
      // of staying on the cropped ultra-wide until the next zoom change.
      [self closeCloseRangeFocusWindowLocked];
      [self->_captureDevice setSubjectAreaChangeMonitoringEnabled:NO];
      [self->_captureDevice unlockForConfiguration];
      // Only a tap's point is reported: monitoring may also have been turned
      // on by the AF detector's macro window, with no tap to release.
      BOOL hadTapPoint = self->_tapPointActive;
      self->_tapPointActive = NO;
      void (^released)(NSString *) = self.onTapMeteringReleased;
      if (hadTapPoint && released != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
          released(@"subject area changed");
        });
      }
    } else {
      NSLog(@"CamerAwesome: subject-area change not applied, lockForConfiguration failed: %@", lockError.localizedDescription);
    }
  });
}

- (void)receivedImageFromStream {
  [self.imageStreamController receivedImageFromStream];
}

/// Get the first available camera on device (front or rear).
///
/// For the back position we prefer the broadest virtual multi-camera device
/// available — triple → dual-wide → dual — so the AVCaptureSession can cross
/// 1× (wide ↔ ultra-wide) and any optical step internally via
/// `setVideoZoomFactor` without rebinding inputs. Rebinds produce a ~150–300 ms
/// black frame plus an auto-exposure re-settle on every crossing; staying on a
/// single virtual device removes both. Falls back to the individual wide-angle
/// for older single-sensor phones, and unconditionally for `.front` (no
/// virtual front-facing equivalents exist).
- (NSString *)selectAvailableCamera:(PigeonSensorPosition)sensor {
  if (_captureDeviceId != nil) {
    return _captureDeviceId;
  }

  AVCaptureDevicePosition cameraPosition = (sensor == PigeonSensorPositionFront)
      ? AVCaptureDevicePositionFront
      : AVCaptureDevicePositionBack;

  NSMutableArray<AVCaptureDeviceType> *types = [NSMutableArray array];
  if (cameraPosition == AVCaptureDevicePositionBack) {
    [types addObject:AVCaptureDeviceTypeBuiltInTripleCamera];
    [types addObject:AVCaptureDeviceTypeBuiltInDualWideCamera];
    [types addObject:AVCaptureDeviceTypeBuiltInDualCamera];
  }
  [types addObject:AVCaptureDeviceTypeBuiltInWideAngleCamera];

  AVCaptureDeviceDiscoverySession *discoverySession = [AVCaptureDeviceDiscoverySession
                                                       discoverySessionWithDeviceTypes:types
                                                       mediaType:AVMediaTypeVideo
                                                       position:cameraPosition];

  // Iterate `types` explicitly rather than relying on the discovery session's
  // ordering so the preference is unambiguous regardless of how AVFoundation
  // chooses to sort its devices array.
  for (AVCaptureDeviceType preferredType in types) {
    for (AVCaptureDevice *device in discoverySession.devices) {
      if ([device.deviceType isEqualToString:preferredType]) {
        return [device uniqueID];
      }
    }
  }
  return nil;
}

/// Set capture mode between Photo & Video mode
- (void)setCaptureMode:(CaptureModes)captureMode error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error {
  if (_videoController.isRecording) {
    *error = [FlutterError errorWithCode:@"CAPTURE_MODE" message:@"impossible to change capture mode, video already recording" details:@""];
    return;
  }
  
  _captureMode = captureMode;

  // The reconfiguration runs on the capture queue, as one atomic change
  // (MIN-4185). A format or preset change on a running session — plus, for
  // video, attaching the microphone — blocks its thread for a few hundred ms;
  // on the main thread that froze every Flutter frame with it (a platform view
  // ties Flutter's frames to the main thread), so the app's whole switch
  // animation stalled. -runAfterSessionWork: queues behind it.
  dispatch_async(_dispatchQueue, ^{
    // The whole switch under _videoOutputLock: committing the new format re-validates
    // the data output's videoSettings (MIN-7683).
    @synchronized (self->_videoOutputLock) {
      [self->_captureSession beginConfiguration];
      // Video mode arms what a recording needs from the data output up front —
      // BGRA buffers (MIN-3084) and the connection on (MIN-3077) — inside this
      // switch, under the app's still. Flipping them as a recording starts and
      // stops reconfigured the running session, and the preview blinked black.
      self->_forceBGRAAnalysisForRecording = captureMode == Video && self->_requestedAnalysisFormat == nv21;
      [self updateAnalysisConnectionState];
      // Re-run the session config for the new mode (MIN-3098): Photo/Preview
      // picks the tuned low-power preview format (+ video-HDR off, fps cap);
      // Video restores the full-quality video preset (+ auto HDR). Without this
      // the low-power preview format would leak into a recording — or the video
      // config into the idle preview.
      [self setBestPreviewQuality];

      // The microphone joins whenever it is allowed, even with the sound toggle
      // off (MIN-6820): the toggle then only decides whether a recording writes
      // its sound (-setRecordsAudio:), so flipping it never reconfigures the
      // running session. Attaching it here happens under the switch's still.
      BOOL microphoneAllowed = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
      if (captureMode == Video && (self->_videoController.isAudioEnabled || microphoneAllowed)) {
        [self setUpCaptureSessionForAudioError:^(NSError *audioError) {
          // Audio is best-effort. If the microphone can't be set up (permission
          // denied, or no usable audio device — e.g. "Cannot use iPad
          // Microphone") we record silent video instead of failing the
          // capture-mode switch. Disabling audio here keeps the recorder from
          // waiting on samples that never arrive. The Flutter layer owns the
          // microphone-permission UX.
          [self->_videoController setIsAudioEnabled:NO];
          NSLog(@"camerawesome: microphone unavailable, recording video without audio (%@)", audioError.localizedDescription);
        }];
      } else if (captureMode != Video && !self->_videoController.isAudioEnabled) {
        // Held only for video with the sound off: photo mode lets it go, under
        // the same still. With the sound on it stays, as it always has.
        [self removeAudioFromSession];
      }
      [self->_captureSession commitConfiguration];
    }
  });
}

- (void)runAfterSessionWork:(dispatch_block_t)block {
  dispatch_async(_dispatchQueue, ^{
    dispatch_async(dispatch_get_main_queue(), block);
  });
}

#pragma mark - Photo/video switch still (MIN-4185)

- (void)captureFreezeFrameWithWidth:(CGFloat)width completion:(void (^)(NSDictionary *_Nullable))completion {
  dispatch_async(_dispatchQueue, ^{
    if (self->_freezeFrameCompletion != nil) {
      self->_freezeFrameCompletion(nil);
    }
    __block BOOL answered = NO;
    __weak SingleCameraPreview *weakSelf = self;
    void (^answer)(NSDictionary *) = ^(NSDictionary *frame) {
      // Capture queue only — the frame and the timeout race on it.
      if (answered) {
        return;
      }
      answered = YES;
      SingleCameraPreview *strongSelf = weakSelf;
      if (strongSelf != nil) {
        strongSelf->_freezeFrameCompletion = nil;
        [strongSelf updateAnalysisConnectionState];
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        completion(frame);
      });
    };
    self->_freezeFrameCompletion = answer;
    self->_freezeFrameWidth = width;
    // The data connection is off while nothing reads it (MIN-3077); a frame
    // follows within a frame or two of switching it on.
    [self updateAnalysisConnectionState];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), self->_dispatchQueue, ^{
      answer(nil);
    });
  });
}

/// Capture queue. A [_freezeFrameWidth]-wide, blurred, RGBA copy of [buffer],
/// mirrored like the preview: {width, height, pixels}.
- (nullable NSDictionary *)freezeFrameFromPixelBuffer:(CVPixelBufferRef)buffer {
  CIImage *frame = [CIImage imageWithCVPixelBuffer:buffer];
  CGRect extent = frame.extent;
  if (CGRectIsEmpty(extent)) {
    return nil;
  }
  // The data connection always mirrors the front camera; the preview only
  // when mirroring is on.
  BOOL dataMirrored = _captureConnection != nil && _captureConnection.isVideoMirrored;
  BOOL previewMirrored = _previewConnection != nil && _previewConnection.isVideoMirrored;
  if (dataMirrored != previewMirrored) {
    frame = [frame imageByApplyingTransform:CGAffineTransformMake(-1, 0, 0, 1, CGRectGetMaxX(extent) + CGRectGetMinX(extent), 0)];
  }
  CGFloat scale = MIN(1.0, _freezeFrameWidth / extent.size.width);
  frame = [frame imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
  CGRect small = CGRectIntegral(frame.extent);
  // Clamped first so the edges don't fade to transparent.
  CIImage *blurred = [[frame imageByClampingToExtent] imageByApplyingGaussianBlurWithSigma:MAX(2.0, small.size.width / 24.0)];
  blurred = [blurred imageByCroppingToRect:small];
  size_t width = (size_t)small.size.width;
  size_t height = (size_t)small.size.height;
  if (width == 0 || height == 0) {
    return nil;
  }
  if (_freezeFrameContext == nil) {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    _freezeFrameContext = [CIContext contextWithOptions:@{kCIContextWorkingColorSpace : (__bridge id)srgb}];
    CGColorSpaceRelease(srgb);
  }
  NSMutableData *pixels = [NSMutableData dataWithLength:width * height * 4];
  CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  [_freezeFrameContext render:blurred
                     toBitmap:pixels.mutableBytes
                     rowBytes:width * 4
                       bounds:small
                       format:kCIFormatRGBA8
                   colorSpace:srgb];
  CGColorSpaceRelease(srgb);
  return @{
    @"width" : @(width),
    @"height" : @(height),
    @"pixels" : [FlutterStandardTypedData typedDataWithBytes:pixels],
  };
}

- (void)refresh {
  if ([_captureSession isRunning]) {
    [self stop];
  }
  [self start];
}

# pragma mark - Camera picture

/// Take the picture into the given path
- (void)takePictureAtPath:(NSString *)path completion:(nonnull void (^)(NSNumber * _Nullable, FlutterError * _Nullable))completion {
  // Fire the shutter immediately on press, matching the native Camera app.
  // Blocking to let AF/AE settle first delayed the capture enough that a moving
  // camera produced a moved/blurry shot (Salvos report) — the frame was taken a
  // moment after the tap, by which point the framing had already changed.
  [self capturePictureAtPath:path completion:completion];
}

- (void)capturePictureAtPath:(NSString *)path completion:(nonnull void (^)(NSNumber * _Nullable, FlutterError * _Nullable))completion {
  // Use the override if the caller set one via setCaptureOrientationOverride;
  // otherwise fall back to the device's physical orientation as reported by
  // the motion sensor.
  UIDeviceOrientation captureOrientation = _captureOrientationOverride != nil
      ? (UIDeviceOrientation)[_captureOrientationOverride integerValue]
      : _motionController.deviceOrientation;

  // Instanciate camera picture obj
  CameraPictureController *cameraPicture = [[CameraPictureController alloc] initWithPath:path
                                                                             orientation:captureOrientation
                                                                          sensorPosition:_cameraSensorPosition
                                                                         saveGPSLocation:_saveGPSLocation
                                                                       mirrorFrontCamera:_mirrorFrontCamera
                                                                             aspectRatio:_aspectRatio
                                                                              completion:completion
                                                                                callback:^{
    // If flash mode is always on, restore it back after photo is taken
    if (self->_torchMode == AVCaptureTorchModeOn) {
      [self->_captureDevice lockForConfiguration:nil];
      [self->_captureDevice setTorchMode:AVCaptureTorchModeOn];
      [self->_captureDevice unlockForConfiguration];
    }
    
    completion(@(YES), nil);
  }];
  
  // Create settings instance
  AVCapturePhotoSettings *settings = [AVCapturePhotoSettings photoSettings];
  [settings setFlashMode:_flashMode];
  [settings setHighResolutionPhotoEnabled:YES];

  // Request the still at the output's configured maximum (set per active format
  // in -applyMaxPhotoDimensions: ~12MP, not the sensor max — MIN-3080) so the
  // photo stays high-res even though the analysis stream pins a small video
  // format (MIN-3066). Must be ≤ the output's maxPhotoDimensions; reading it
  // back keeps the two in lockstep. On pre-iOS-16 the highResolutionPhotoEnabled
  // flag above remains the ceiling.
  if (@available(iOS 16.0, *)) {
    CMVideoDimensions outputMax = _capturePhotoOutput.maxPhotoDimensions;
    if (outputMax.width > 0 && outputMax.height > 0) {
      settings.maxPhotoDimensions = outputMax;
    }
  }

  // Opt into the modern processing pipeline (Smart HDR / Deep Fusion) at the
  // same tier as the output ceiling — memory-gated so constrained iPads request
  // Speed and skip the full-sensor Deep-Fusion memory spike that freezes the
  // camera (MIN-3176). Matches maxPhotoQualityPrioritization set in
  // initCameraPreview, so it never exceeds the ceiling.
  if (@available(iOS 13.0, *)) {
    settings.photoQualityPrioritization = [self preferredPhotoQualityPrioritization];
  }

  [_capturePhotoOutput capturePhotoWithSettings:settings
                                       delegate:cameraPicture];
  
}

# pragma mark - Camera video
/// Record video into the given path
- (void)recordVideoAtPath:(NSString *)path completion:(nonnull void (^)(FlutterError * _Nullable))completion {
  if (!_videoController.isRecording) {
    // The video writer is pinned to 32BGRA, so an nv21 analysis stream must
    // hand the output back to BGRA for the duration of the recording
    // (MIN-3084). Done BEFORE the recording starts so a failure can abort it
    // cleanly: if BGRA didn't stick (theoretical — transiently absent from
    // availableVideoCVPixelFormatTypes), every frame would be dropped by the
    // BGRA-only forward guard and the recording would complete "successfully"
    // as an empty file. Skip the session reconfigure entirely for the common
    // BGRA-stream case.
    // Video mode normally has it armed already (-setCaptureMode:), so this
    // reconfigures nothing.
    // Read and switched under _videoOutputLock, like every other videoSettings
    // access (MIN-7683).
    BOOL bgraFailed = NO;
    @synchronized (_videoOutputLock) {
      NSNumber *current = _captureVideoOutput.videoSettings[(NSString *)kCVPixelBufferPixelFormatTypeKey];
      if (_requestedAnalysisFormat == nv21 && (current == nil || current.unsignedIntValue != kCVPixelFormatType_32BGRA)) {
        _forceBGRAAnalysisForRecording = YES;
        [self applyAnalysisOutputDownscale];
        NSNumber *applied = _captureVideoOutput.videoSettings[(NSString *)kCVPixelBufferPixelFormatTypeKey];
        bgraFailed = applied == nil || applied.unsignedIntValue != kCVPixelFormatType_32BGRA;
      }
    }
    if (bgraFailed) {
      [self clearForceBGRAAnalysisForRecording];
      completion([FlutterError errorWithCode:@"VIDEO_ERROR"
                                     message:@"analysis output could not switch back to BGRA for recording"
                                     details:@""]);
      return;
    }
    // Any startup failure after the BGRA flip must restore the nv21 format —
    // stopRecordingVideo never runs for a recording that never started, so the
    // force flag would otherwise stay latched and the stream would silently
    // lose its luma payload for the rest of the session (MIN-3084).
    void (^recordingCompletion)(FlutterError *_Nullable) = ^(FlutterError *_Nullable error) {
      if (error != nil) {
        [self clearForceBGRAAnalysisForRecording];
      }
      completion(error);
    };
    [_videoController recordVideoAtPath:path captureDevice:_captureDevice orientation:_motionController.deviceOrientation audioSetupCallback:^{
      @synchronized (self->_videoOutputLock) {
        [self setUpCaptureSessionForAudioError:^(NSError *error) {
          recordingCompletion([FlutterError errorWithCode:@"VIDEO_ERROR" message:@"error when trying to setup audio" details:[error localizedDescription]]);
        }];
      }
    } videoWriterCallback:^{
      if (self->_videoController.isAudioEnabled) {
        [self->_audioOutput setSampleBufferDelegate:self queue:self->_dispatchQueue];
      }
      [self->_captureVideoOutput setSampleBufferDelegate:self queue:self->_dispatchQueue];
      // Recording consumes the video-data output — force its connection on (the
      // isRecording flag may not be observable yet at this point, so don't rely
      // on -updateAnalysisConnectionState here) (MIN-3077).
      if (self->_captureConnection != nil) {
        self->_captureConnection.enabled = YES;
      }

      recordingCompletion(nil);
    } options:_videoOptions quality: _recordingQuality completion:recordingCompletion];
    // Off the main thread and ahead of the frames queued behind it (MIN-4185).
    dispatch_async(_dispatchQueue, ^{
      [self->_videoController startWriterForRecording];
    });
  } else {
    completion([FlutterError errorWithCode:@"VIDEO_ERROR" message:@"already recording video" details:@""]);
  }
}

/// Pause video recording
- (void)pauseVideoRecording {
  [_videoController pauseVideoRecording];
}

/// Resume video recording after being paused
- (void)resumeVideoRecording {
  [_videoController resumeVideoRecording];
}

/// Stop recording video
- (void)stopRecordingVideo:(nonnull void (^)(NSNumber * _Nullable, FlutterError * _Nullable))completion {
  if (_videoController.isRecording) {
    __weak typeof(self) weakSelf = self;
    [_videoController stopRecordingVideo:^(NSNumber *_Nullable ok, FlutterError *_Nullable err) {
      // Recording no longer consumes the video-data output — re-gate the
      // connection so the idle preview stops producing dropped frames (MIN-3077).
      [weakSelf updateAnalysisConnectionState];
      // Restore the nv21 (YUV) analysis format that recording forced back to
      // BGRA (MIN-3084).
      [weakSelf clearForceBGRAAnalysisForRecording];
      completion(ok, err);
    }];
  } else {
    completion(@(NO), [FlutterError errorWithCode:@"VIDEO_ERROR" message:@"video is not recording" details:@""]);
  }
}

/// Set audio recording mode. Turning it off also releases the microphone, so
/// another recorder (the app's voice notes) can take it.
- (void)setRecordingAudioMode:(bool)isAudioEnabled completion:(void(^)(NSNumber *_Nullable, FlutterError *_Nullable))completion {
  if (_videoController.isRecording) {
    completion(@(NO), [FlutterError errorWithCode:@"CHANGE_AUDIO_MODE" message:@"impossible to change audio mode, video already recording" details:@""]);
    return;
  }
  [_videoController setIsAudioEnabled:isAudioEnabled];
  [_videoController setAudioIsDisconnected:YES];
  // On the capture queue, off the platform thread (MIN-6820), and in order
  // with the -setRecordsAudio: and mode-switch work queued before it: a
  // microphone attach still waiting there can't land after this release.
  dispatch_async(_dispatchQueue, ^{
    // Same lock as every other configuration and start/stop (MIN-7683).
    @synchronized (self->_videoOutputLock) {
      [self->_captureSession beginConfiguration];
      [self removeAudioFromSession];
      [self->_captureSession commitConfiguration];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(@(YES), nil);
    });
  });
}

- (void)setRecordsAudio:(bool)recordsAudio completion:(void (^)(FlutterError *_Nullable))completion {
  if (_videoController.isRecording) {
    completion([FlutterError errorWithCode:@"CHANGE_AUDIO_MODE" message:@"impossible to change audio mode, video already recording" details:@""]);
    return;
  }
  // A recording reads this as it starts: with it off the writer has no audio
  // track and the audio output's samples are dropped, so the microphone can
  // stay attached and the session is left alone.
  [_videoController setIsAudioEnabled:recordsAudio];
  CaptureModes captureMode = _captureMode;
  BOOL microphoneAllowed = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
  // Session work stays on the capture queue, in order with the mode switches
  // and releases queued there. The only change ever made is attaching a
  // microphone video mode doesn't have yet — one granted just now, or one a
  // voice note released — on the same terms as -setCaptureMode: (allowed, or
  // asked for), so the next toggle has nothing to attach.
  dispatch_async(_dispatchQueue, ^{
    if (captureMode == Video && (recordsAudio || microphoneAllowed) && ![self hasAudioInput]) {
      VideoController *videoController = self->_videoController;
      // Same lock as every other configuration and start/stop (MIN-7683).
      @synchronized (self->_videoOutputLock) {
        [self->_captureSession beginConfiguration];
        [self setUpCaptureSessionForAudioError:^(NSError *audioError) {
          [videoController setIsAudioEnabled:NO];
          NSLog(@"camerawesome: microphone unavailable, recording video without audio (%@)", audioError.localizedDescription);
        }];
        [self->_captureSession commitConfiguration];
      }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(nil);
    });
  });
}

# pragma mark - Audio

/// Whether the session has a microphone attached.
- (BOOL)hasAudioInput {
  for (AVCaptureInput *input in [_captureSession inputs]) {
    for (AVCaptureInputPort *port in input.ports) {
      if ([[port mediaType] isEqual:AVMediaTypeAudio]) {
        return YES;
      }
    }
  }
  return NO;
}

/// Detaches the microphone (input and output). Call inside a configuration
/// block, on the capture queue.
- (void)removeAudioFromSession {
  for (AVCaptureInput *input in [_captureSession inputs]) {
    for (AVCaptureInputPort *port in input.ports) {
      if ([[port mediaType] isEqual:AVMediaTypeAudio]) {
        [_captureSession removeInput:input];
        break;
      }
    }
  }
  if (_audioOutput != nil) {
    [_captureSession removeOutput:_audioOutput];
  }
  [_videoController setIsAudioSetup:NO];
}

/// Setup audio channel to record audio
- (void)setUpCaptureSessionForAudioError:(nonnull void (^)(NSError *))error {
  // Already attached (MIN-6820): video mode keeps the microphone across sound
  // toggles and mode switches, and a second input would be refused anyway.
  if ([self hasAudioInput] && _audioOutput != nil && [[_captureSession outputs] containsObject:_audioOutput]) {
    [_videoController setIsAudioSetup:YES];
    return;
  }
  NSError *audioError = nil;
  // Create a device input with the device and add it to the session.
  // Setup the audio input.
  AVCaptureDevice *audioDevice = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
  AVCaptureDeviceInput *audioInput = [AVCaptureDeviceInput deviceInputWithDevice:audioDevice
                                                                           error:&audioError];
  if (audioError || audioInput == nil) {
    [_videoController setIsAudioSetup:NO];
    error(audioError);
    return;
  }

  // Setup the audio output.
  _audioOutput = [[AVCaptureAudioDataOutput alloc] init];
  
  if ([_captureSession canAddInput:audioInput]) {
    [_captureSession addInput:audioInput];
    
    if ([_captureSession canAddOutput:_audioOutput]) {
      [_captureSession addOutput:_audioOutput];
      [_videoController setIsAudioSetup:YES];
    } else {
      // No input without its output: -hasAudioInput would skip the next setup.
      [_captureSession removeInput:audioInput];
      [_videoController setIsAudioSetup:NO];
    }
  }
}

# pragma mark - Camera Delegates

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
  if (output == _captureVideoOutput) {
    void (^freezeFrame)(NSDictionary *) = _freezeFrameCompletion;
    if (freezeFrame != nil) {
      CVPixelBufferRef frameBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
      freezeFrame(frameBuffer != nil ? [self freezeFrameFromPixelBuffer:frameBuffer] : nil);
    }

    // MIN-2406: the on-screen preview is the native AVCaptureVideoPreviewLayer
    // (hosted in a PlatformView), so we no longer pump frames into the Flutter
    // preview Texture. Doing so would run a second, redundant preview pipeline
    // — extra memory plus a per-frame CFRetain of the pixel buffer on the
    // capture queue — which on iPad contributes to memory-pressure crashes.
    // The texture stays *registered* (readiness gate / filter thumbnail) but
    // unfed; the GPU preview layer is the display path.
    //
    // MIN-3655 exception: while a colour filter is active, these frames also
    // drive the filtered display layer the platform view composites over the
    // (untouched) preview layer — the preview itself never leaves the native
    // path. Sharpness follows the analysis output's downscaled buffer size
    // while filtered.
    if (self.previewFilterActive) {
      [self renderFilteredPreviewFrame:sampleBuffer];
    }

    // Send to image stream controller if enabled
    if (_imageStreamController.streamImages) {
        [_imageStreamController captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection orientation:_motionController.deviceOrientation];
    }

    // Send to video recording controller if recording
    if (_videoController.isRecording) {
      // Ensure VideoController's captureOutput can handle being called multiple times for the same timestamp (once for video, once for audio)
      // or ensure it only processes the video buffer here.
      // Assuming it can differentiate based on 'output' or buffer type.
      //
      // Only forward 32BGRA buffers: the writer's pixel-buffer adaptor is
      // pinned to 32BGRA, and YUV frames can still be in flight for a beat
      // after recording start switches an nv21 analysis stream back to BGRA
      // (the settings change and this delegate race on different mechanisms)
      // (MIN-3084).
      CVPixelBufferRef recordingBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
      if (recordingBuffer != nil && CVPixelBufferGetPixelFormatType(recordingBuffer) == kCVPixelFormatType_32BGRA) {
        [_videoController captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection captureVideoOutput:_captureVideoOutput];
      }
    }
  } else if (output == _audioOutput) {
    // Send audio buffers only to video recording controller if recording & audio enabled
    if (_videoController.isRecording && _videoController.isAudioEnabled) {
      [_videoController captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection captureVideoOutput:nil]; // Pass nil for video output for audio
    }
  }
}

@end
