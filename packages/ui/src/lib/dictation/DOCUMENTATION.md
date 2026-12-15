# Dictation capture and transport

## Ownership

This module owns microphone capture, chunk conversion, ordered replay and the runtime-scoped dictation connection. The server owns recognition and optional correction.

## Invariants

- PCM segments stay buffered until completion. Reconnect resumes the same dictation and replays from the server's last acknowledged sequence; a fresh stream can replay from the first segment. A failed start retains segments for retry, and finish surfaces the failure.
- Microphone level subscriptions bypass React state because audio-rate updates otherwise redraw the entire overlay. Capture emits mono 16 kHz PCM16LE chunks while preserving a separate live waveform signal.
- Audio context creation and resume occur inside the starting gesture before permission resolves. A stopped pending start retires its graph immediately and releases a late stream; it reports no error to an owner that has already gone away.
- Stopping flushes the tail and releases the microphone without awaiting slow context closure, allowing transcription and a new capture to proceed. Cleanup cannot leave a cancelled start pending until an error arrives.
- WebSocket URLs resolve at connection time, and a runtime switch closes the socket and fails outstanding dictations, ending a recording as failed so its audio reaches the new host only through an explicit retry; a dial that was still opening at the switch is closed when it becomes ready, never installed. URL auth is minted before upgrade, inside the connect timeout, so a stalled token fetch cannot hold the reconnect budget open; a cold recognition engine has startup headroom, and readiness waits for the server's frame rather than socket open alone. Socket close supplies the useful failure reason, with an error fallback if close never arrives.
- While recording or finishing, a dropped socket retries within a 15 s budget. Pending starts are sent on readiness, and the sender resends a pending finish only after the replay on that socket drained; a replay cut off by another drop leaves the finish to the resume on the next socket. A new microphone segment resumes only a stream the client still keeps alive, so the tail flushed after a failed or switched-away recording stays in the buffer. A dictation has at most one start in flight: a resume while the resent start waits for its ack joins it, because a second entry would replace the first and its timeout would later fail the recording.
- An unsolicited stream error reaches the capture hook, which stops the microphone and moves a recording to failed with its audio and partial transcript kept for retry or salvage. When the budget runs out, every open dictation gets such an error, so a recording with nothing pending still ends. During a finish the finish itself reports the failure, once.
- The sender never forgets a stream silently: `cancel` and `clearAll` tell the server, because a stream left open there keeps the speech model loaded. A finished stream is dropped when its text arrives; a failed one is cancelled at once, since a retry replays into a new stream. Stopping capture flushes the microphone tail, which opens a stream when none exists, so a cancel stops capture first and drops the stream after it.
- `stream_released` during a recording keeps the microphone and the buffered audio; the next segment or the confirm opens a new id and replays from the first segment. The released id, then the new one from before its connection, stay active, so a runtime switch still fails the recording and its audio never reaches another host by itself; a reconnect alone does not reopen it, because that would reload the model for a silent microphone.
- Cancel ends a dictation in the client even while the socket is down: its pending start and finish are dropped, so a reconnect neither resends them nor keeps dialing for it, and a start that answers after the cancel reports nothing.

## Decisions

### Why a stalled capture graph is rebuilt instead of trusted

`ScriptProcessorNode` is clocked by the `AudioContext` render loop, and that loop runs off the platform output stream. On Android WebViews, after the VOIP routing switch or after the screen wakes, the loop stops without an error: `ctx.state` stays `running`, the microphone track stays live, and `onaudioprocess` never fires, so a recording continues as silence. The capture watchdog (`everyDelay`, `STALL_CHECK_MS`) rebuilds the graph when render callbacks stop arriving for `STALL_AFTER_MS`; a fresh graph usually renders at once, so a dead first attempt recovers in about half a second. A track `ended` event, which a Bluetooth route change produces, rebuilds immediately instead of waiting for the watchdog. After `MAX_SESSION_RECOVERIES` failed rebuilds the capture fails out loud instead of streaming silence. The PCM chunk buffer lives on the hook rather than on the graph, so a rebuild keeps the speech heard before the stall.

### Why Android captures plain microphone audio

Requesting `echoCancellation` sends Android capture through `AUDIO_SOURCE_VOICE_COMMUNICATION`: the platform enters telephony mode, selects the VOIP record use case and renegotiates SCO/LE-Audio routing for headsets. Both switches are racy on shipping devices, and they are what triggers the stall above. Dictation PCM goes to a server-side STT that needs no in-browser processing, so Android captures plain microphone audio; with a headset that records on the phone microphone, which is the stable path. `audio-input-constraints.ts` carries the two constraint sets and the platform check.
