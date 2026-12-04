import { GUEST_MICROPHONE_FRAME_MAX, HostRequestError } from '@openchamber/sdk';

import { audioCaptureConstraints } from '../audio-input-constraints';
import { create } from 'zustand';

export const useGuestListeningStore = create<{ captureCountByGuest: Record<string, number> }>(() => ({
  captureCountByGuest: {},
}));

export const markGuestListening = (guestId: string): (() => void) => {
  const change = (delta: number) => useGuestListeningStore.setState((state) => {
    const count = (state.captureCountByGuest[guestId] ?? 0) + delta;
    const { [guestId]: _previous, ...rest } = state.captureCountByGuest;
    void _previous;
    return { captureCountByGuest: count > 0 ? { ...rest, [guestId]: count } : rest };
  });
  change(1);
  let released = false;
  return () => {
    if (released) return;
    released = true;
    change(-1);
  };
};

export type GuestMicrophoneCapture = {
  stop: () => void;
};

type StartOptions = {
  sampleRate: number;
  onSamples: (samples: Float32Array<ArrayBuffer>) => void;
  onDeviceLost: () => void;
};

const BLOCK_SAMPLES = 1024;
const RESUME_WAIT_MS = 2000;

export const canCaptureGuestMicrophone = (): boolean => (
  typeof navigator !== 'undefined'
  && typeof navigator.mediaDevices?.getUserMedia === 'function'
  && typeof globalThis.AudioContext === 'function'
);

const captureError = (name: string): HostRequestError => {
  if (name === 'NotAllowedError' || name === 'SecurityError') {
    return new HostRequestError('DENIED', 'Microphone access was refused.');
  }
  if (name === 'NotFoundError' || name === 'OverconstrainedError') {
    return new HostRequestError('NOT_FOUND', 'No microphone is connected.');
  }
  if (name === 'NotReadableError' || name === 'AbortError') {
    return new HostRequestError('HOST_REJECTED', 'The microphone is in use or could not start.');
  }
  return new HostRequestError('HOST_REJECTED', 'The microphone could not start.');
};

const STALL_CHECK_MS = 250;
const STALL_AFTER_MS = 600;
const MAX_REBUILDS = 3;

interface LiveGraph {
  stream: MediaStream;
  context: AudioContext;
  source: MediaStreamAudioSourceNode;
  processor: ScriptProcessorNode;
  mute: GainNode;
  lastAudioAt: number;
  watchdog: ReturnType<typeof setInterval> | null;
}

/**
 * The capture below is clocked by the AudioContext render loop (a
 * ScriptProcessorNode), so platform-side stalls of that loop - observed on
 * Android WebViews after the VOIP routing switch or after the screen wakes
 * up - leave a "live" microphone that silently delivers nothing and raises
 * no error. A watchdog rebuilds the graph when render callbacks stop
 * arriving; a freshly built graph usually renders immediately, so the guest
 * keeps recording through the hiccup. Only after several failed rebuilds is
 * the capture treated as lost.
 */
export const startGuestMicrophone = async ({ sampleRate, onSamples, onDeviceLost }: StartOptions): Promise<GuestMicrophoneCapture> => {
  if (!canCaptureGuestMicrophone()) {
    throw new HostRequestError('UNSUPPORTED', 'This app cannot capture the microphone.');
  }

  let stopped = false;
  let rebuilding = false;
  let rebuilds = 0;
  let graph: LiveGraph | null = null;

  const teardown = (g: LiveGraph) => {
    if (g.watchdog) {
      clearInterval(g.watchdog);
      g.watchdog = null;
    }
    g.processor.onaudioprocess = null;
    g.source.disconnect();
    g.processor.disconnect();
    g.mute.disconnect();
    for (const track of g.stream.getTracks()) track.stop();
    void g.context.close().catch(() => undefined);
  };

  const build = async (): Promise<LiveGraph> => {
    let stream: MediaStream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: audioCaptureConstraints() });
    } catch (error) {
      throw captureError(error instanceof DOMException ? error.name : '');
    }

    let context: AudioContext;
    try {
      context = new AudioContext({ sampleRate });
    } catch {
      for (const track of stream.getTracks()) track.stop();
      throw new HostRequestError('UNSUPPORTED', `Audio at ${sampleRate} Hz is not supported here.`);
    }
    const source = context.createMediaStreamSource(stream);
    const processor = context.createScriptProcessor(BLOCK_SAMPLES, 1, 1);
    const mute = context.createGain();
    mute.gain.value = 0;

    const g: LiveGraph = { stream, context, source, processor, mute, lastAudioAt: Date.now(), watchdog: null };

    processor.onaudioprocess = (event) => {
      if (stopped || graph !== g) return;
      g.lastAudioAt = Date.now();
      const input = event.inputBuffer.getChannelData(0);
      onSamples(new Float32Array(input.subarray(0, GUEST_MICROPHONE_FRAME_MAX)));
    };
    for (const track of stream.getAudioTracks()) {
      track.addEventListener('ended', () => {
        // Route or device changed (e.g. Bluetooth headset switched): rebuild
        // onto the new default device instead of ending the session.
        if (stopped || graph !== g) return;
        void rebuild(g);
      });
    }
    source.connect(processor);
    processor.connect(mute);
    mute.connect(context.destination);
    if (context.state === 'suspended') {
      await Promise.race([
        context.resume().catch(() => undefined),
        new Promise((resolve) => setTimeout(resolve, RESUME_WAIT_MS)),
      ]);
    }
    if (context.state !== 'running') {
      teardown(g);
      throw new HostRequestError('HOST_REJECTED', 'Audio could not start. Open the microphone from a click.');
    }

    g.watchdog = setInterval(() => {
      if (stopped || graph !== g) return;
      if (typeof document !== 'undefined' && document.hidden) return;
      if (Date.now() - g.lastAudioAt <= STALL_AFTER_MS) return;
      void rebuild(g);
    }, STALL_CHECK_MS);
    return g;
  };

  const rebuild = async (stalled: LiveGraph): Promise<void> => {
    if (stopped || rebuilding || graph !== stalled) return;
    rebuilding = true;
    try {
      rebuilds += 1;
      if (rebuilds > MAX_REBUILDS) {
        stopped = true;
        teardown(stalled);
        graph = null;
        onDeviceLost();
        return;
      }
      teardown(stalled);
      graph = null;
      graph = await build();
    } catch {
      stopped = true;
      onDeviceLost();
    } finally {
      rebuilding = false;
    }
  };

  graph = await build();

  const stop = () => {
    if (stopped) return;
    stopped = true;
    if (graph) {
      teardown(graph);
      graph = null;
    }
  };
  return { stop };
};
