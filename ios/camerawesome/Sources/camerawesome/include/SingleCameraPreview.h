//
//  CameraPreview.h
//  camerawesome
//
//  Created by Dimitri Dessus on 23/07/2020.
//

#include <stdatomic.h>

#import <Flutter/Flutter.h>
#import <AVFoundation/AVFoundation.h>
#import <libkern/OSAtomic.h>
#import <Foundation/Foundation.h>

#import "MotionController.h"
#import "LocationController.h"
#import "VideoController.h"
#import "ImageStreamController.h"
#import "CameraSensor.h"
#import "CaptureModes.h"
#import "CameraFlash.h"
#import "CameraQualities.h"
#import "CameraPictureController.h"
#import "PermissionsController.h"
#import "AspectRatio.h"
#import "CameraSensorType.h"
#import "PhysicalButtonController.h"
#import "InputAnalysisImageFormat.h"
#import "CameraPreviewTexture.h"
#import "MultiCameraPreview.h"

NS_ASSUME_NONNULL_BEGIN

@interface SingleCameraPreview : NSObject<AVCaptureVideoDataOutputSampleBufferDelegate,
AVCaptureAudioDataOutputSampleBufferDelegate,
AVCaptureMetadataOutputObjectsDelegate>

// TODO: move this to a single camera ?
@property(readonly, nonatomic) AVCaptureSession *captureSession;
@property(readonly, nonatomic) AVCaptureDevice *captureDevice;
@property(readonly, nonatomic) AVCaptureInput *captureVideoInput;
@property(readonly, nonatomic) AVCaptureConnection *captureConnection;
@property(readonly, nonatomic) AVCaptureVideoDataOutput *captureVideoOutput;
@property(readonly, nonatomic) AVCaptureVideoPreviewLayer *previewLayer;
@property(readonly, nonatomic) AVCapturePhotoOutput *capturePhotoOutput;

@property(readonly, nonatomic) UIDeviceOrientation deviceOrientation;
@property(readonly, nonatomic) AVCaptureFlashMode flashMode;
@property(readonly, nonatomic) AVCaptureTorchMode torchMode;
@property(readonly, nonatomic) AVCaptureAudioDataOutput *audioOutput;
@property(readonly, nonatomic) PigeonSensorPosition cameraSensorPosition;
@property(readonly, nonatomic) NSString *captureDeviceId;
@property(readonly, nonatomic) CaptureModes captureMode;
@property(readonly, nonatomic) NSString *currentPreset;
@property(readonly, nonatomic) AspectRatio aspectRatio;
@property(readonly, nonatomic) CupertinoVideoOptions *videoOptions;
@property(readonly, nonatomic) VideoRecordingQuality recordingQuality;
@property(readonly, nonatomic) CameraPreviewTexture* previewTexture;
@property(readonly, nonatomic) bool saveGPSLocation;
@property(readonly, nonatomic) bool mirrorFrontCamera;
@property(readonly, nonatomic) CGSize currentPreviewSize;
@property(readonly, nonatomic) ImageStreamController *imageStreamController;
@property(readonly, nonatomic) MotionController *motionController;
@property(readonly, nonatomic) LocationController *locationController;
@property(readonly, nonatomic) VideoController *videoController;
@property(readonly, nonatomic) PhysicalButtonController *physicalButtonController;
@property(readonly, copy) void (^completion)(NSNumber * _Nullable, FlutterError * _Nullable);
@property(nonatomic, copy) void (^onPreviewFrameAvailable)(void);
/// Called on the main queue when a tap-to-focus point is dropped back to
/// full-scene auto without a new tap (a subject-area change), with the
/// reason. The app hides its focus square then. (MIN-6738)
@property(nonatomic, copy, nullable) void (^onTapMeteringReleased)(NSString *reason);
/// Forgets any tapped point or AE/AF lock (the new device starts on full-scene
/// auto, and a pending lock must not pin it) and returns whether there was
/// one. Called by the plugin around a sensor switch. (MIN-6738)
- (BOOL)takeTapMeteringForSensorSwitch;

/// MIN-3655: while a non-identity colour filter is active the preview stays
/// fully native — the container view overlays [filteredPreviewLayer] (an
/// AVSampleBufferDisplayLayer showing GPU-filtered frames from the video-data
/// output) on top of the untouched AVCaptureVideoPreviewLayer. Nil while no
/// filter is active. Toggled from [CamerawesomePlugin
/// setFilterMatrix:bakeCaptures:compatiblePreview:error:], which
/// also forces the video-data connection on so frames flow even when nothing
/// else consumes them.
@property(nonatomic, strong, nullable, readonly) AVSampleBufferDisplayLayer *filteredPreviewLayer;

/// Whether a non-identity preview colour filter is active.
@property(nonatomic, assign, readonly) BOOL previewFilterActive;

/// Applies (or, with nil, clears) the 4×5 row-major colour matrix used to
/// filter the on-screen preview. Main thread only.
- (void)setPreviewColorMatrix:(nullable NSArray<NSNumber *> *)matrix;

/// When non-nil, overrides [motionController.deviceOrientation] at picture-
/// capture time so the JPEG's EXIF Orientation is tagged for the requested
/// orientation regardless of how the user is physically holding the device.
/// Wraps a UIDeviceOrientation value; set to nil to resume sensor-driven
/// behavior. See [CamerawesomePlugin setCaptureOrientationOverrideOrientation:].
@property(nonatomic, strong, nullable) NSNumber *captureOrientationOverride;

/// Flutter sink for the "camerawesome/qrcodes" event channel (MIN-3077).
/// Receives the decoded string of a detected QR code, always on the main
/// queue. QR detection uses the hardware AVCaptureMetadataOutput reader, so
/// the app no longer runs the CPU image-analysis stream just to scan QR codes.
@property(nonatomic, copy, nullable) FlutterEventSink qrCodeEventSink;

/// The pixel format the Dart analysis stream asked for (MIN-3084). bgra8888
/// (the default, required by the MLKit consumers) keeps the historical 32BGRA
/// output; nv21 switches the data output to biplanar YUV so only the luma (Y)
/// plane crosses the bridge — ~4x less transfer for the AprilTag detector.
/// Update via -updateRequestedAnalysisFormat:width:, never directly.
@property(readonly, nonatomic) InputAnalysisImageFormat requestedAnalysisFormat;

- (instancetype)initWithCameraSensor:(PigeonSensorPosition)sensor
                        videoOptions:(nullable CupertinoVideoOptions *)videoOptions
                    recordingQuality:(VideoRecordingQuality)recordingQuality
                        streamImages:(BOOL)streamImages
                   mirrorFrontCamera:(BOOL)mirrorFrontCamera
                enablePhysicalButton:(BOOL)enablePhysicalButton
                     aspectRatioMode:(AspectRatio)aspectRatioMode
                         captureMode:(CaptureModes)captureMode
                          completion:(nonnull void (^)(NSNumber * _Nullable, FlutterError * _Nullable))completion
                       dispatchQueue:(dispatch_queue_t)dispatchQueue;
- (void)setImageStreamEvent:(FlutterEventSink)imageStreamEventSink;
- (void)setOrientationEventSink:(FlutterEventSink)orientationEventSink;
- (void)setPhysicalButtonEventSink:(FlutterEventSink)physicalButtonEventSink;
- (void)setPreviewSize:(CGSize)previewSize error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error;
- (void)setFlashMode:(CameraFlashMode)flashMode error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error;
/// Reconfigures the session on the capture queue and returns at once
/// (MIN-4185); -runAfterSessionWork: runs after it.
- (void)setCaptureMode:(CaptureModes)captureMode error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error;
/// Runs [block] on the main queue once every session change queued so far
/// (a capture-mode switch) has been applied.
- (void)runAfterSessionWork:(dispatch_block_t)block;
/// A small blurred copy of the next preview frame, {width, height, pixels
/// (RGBA)}, on the main queue — nil when none arrives within 250 ms (MIN-4185).
- (void)captureFreezeFrameWithWidth:(CGFloat)width completion:(void (^)(NSDictionary *_Nullable))completion;
- (void)setCameraPreset:(CGSize)currentPreviewSize;
- (void)setRecordingAudioMode:(bool)enableAudio completion:(void(^)(NSNumber *_Nullable, FlutterError *_Nullable))completion;
/// Whether the next recording writes sound, without detaching the microphone
/// (MIN-6820). Attaches it, on the capture queue, only when sound is turned on
/// in video mode and none is attached yet. [completion] runs on the main queue.
- (void)setRecordsAudio:(bool)recordsAudio completion:(void (^)(FlutterError *_Nullable))completion;
- (void)pauseVideoRecording;
- (void)resumeVideoRecording;
- (void)receivedImageFromStream;
- (void)setAspectRatio:(AspectRatio)ratio;
- (void)setExifPreferencesGPSLocation:(bool)gpsLocation completion:(void(^)(NSNumber *_Nullable, FlutterError *_Nullable))completion;
- (void)refresh;
- (void)start;
- (void)stop;
- (void)takePictureAtPath:(NSString *)path completion:(nonnull void (^)(NSNumber * _Nullable, FlutterError * _Nullable))completion;
- (void)recordVideoAtPath:(NSString *)path completion:(nonnull void (^)(FlutterError * _Nullable))completion;
- (void)stopRecordingVideo:(nonnull void (^)(NSNumber * _Nullable, FlutterError * _Nullable))completion;
- (void)focusOnPoint:(CGPoint)position preview:(CGSize)preview iosFocusSettings:(nullable IOSFocusSettings *)settings error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error;
- (void)dispose;
- (void)setSensor:(PigeonSensor *)sensor;
- (void)setZoom:(float)value error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error;
- (void)setMirrorFrontCamera:(bool)value error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error;
- (CGFloat)getMaxZoom;
- (CGFloat)getMinZoom;
- (CGSize)getEffectivPreviewSize;
- (void)setUpCaptureSessionForAudioError:(nonnull void (^)(NSError *))error;
- (void)setBrightness:(NSNumber *)brightness error:(FlutterError * _Nullable __autoreleasing * _Nonnull)error;
- (void)applyFrameRateCap;
- (void)applyFrameRateCapAsync;
- (void)updateAnalysisConnectionState;
/// The format and long edge (px) the Dart analysis stream asked for; a width of
/// 0 keeps the built-in 1024 cap (-applyAnalysisOutputDownscale, MIN-3475).
/// Applied on the camera's queue, so it never waits on the main thread for a
/// session that is starting (MIN-7934).
- (void)updateRequestedAnalysisFormat:(InputAnalysisImageFormat)format width:(int)width;
/// Bias this session for close-range code scanning (MIN-3475): re-allows the
/// virtual multi-camera's focus-driven fallback to the ultra-wide/macro
/// constituent (suppressed everywhere else since MIN-3071), restricts AF to
/// the near range and drops smooth AF for faster racks. Scanner screens only.
- (void)setCloseRangeScanMode:(BOOL)enabled;
@end

NS_ASSUME_NONNULL_END
