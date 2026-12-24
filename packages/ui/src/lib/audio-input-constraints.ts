const isAndroidPlatform = (): boolean => {
  const userAgent = globalThis.navigator?.userAgent;
  return userAgent !== undefined && /android/i.test(userAgent);
};

export const audioCaptureConstraints = (processing: boolean): MediaTrackConstraints =>
  isAndroidPlatform() || !processing
    ? { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false }
    : { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true };
