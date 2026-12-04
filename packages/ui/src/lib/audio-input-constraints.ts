/**
 * getUserMedia audio constraints for OpenChamber dictation capture.
 *
 * Requesting `echoCancellation` switches Android capture to
 * `AUDIO_SOURCE_VOICE_COMMUNICATION`: the platform enters telephony mode
 * (`setPhoneState(3)`), selects the VOIP record usecase and - with Bluetooth
 * headsets - renegotiates SCO/LE-Audio routing. Both switches are racy on
 * shipping devices: on Android Chromium (including the Capacitor WebView)
 * the AudioContext render loop often never starts after the switch, so
 * `ScriptProcessorNode` delivers nothing while `ctx.state` stays "running"
 * and no error is raised. With Bluetooth headsets the SCO state machine can
 * flap the input route every few seconds and stall real-time audio in other
 * engines as well.
 *
 * Dictation PCM is streamed to a server-side STT which does not benefit
 * from in-browser 3A processing, so on Android we capture plain mic audio.
 * With a headset this records on the phone microphone: the SCO input path is
 * exactly the fragile one, and avoiding it is what makes capture reliable.
 */

export const isAndroidPlatform = (): boolean =>
  typeof navigator !== 'undefined' && /android/i.test(navigator.userAgent || '');

export const audioCaptureConstraints = (): MediaTrackConstraints =>
  isAndroidPlatform()
    ? { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false }
    : { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true };
