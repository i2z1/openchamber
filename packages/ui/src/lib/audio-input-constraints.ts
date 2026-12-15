const isAndroidPlatform = (): boolean =>
  typeof navigator !== 'undefined' && /android/i.test(navigator.userAgent || '');

export const audioCaptureConstraints = (): MediaTrackConstraints =>
  isAndroidPlatform()
    ? { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false }
    : { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true };
