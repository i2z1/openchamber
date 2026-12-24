import { useCallback, useEffect, useMemo, useRef } from 'react';

import { everyDelay } from '../timing/everyDelay';
import { openMicrophone, rescueSilentMicrophone, stopTracks, type SilenceRescue } from '@/lib/microphone';
import { getClientPlatform } from '@/lib/platform';
import { holdDictation } from './dictationHold';

export interface DictationAudioSourceConfig {
    onFrame?: (samples: Int16Array) => void;
    onPcmSegment: (base64Pcm: string) => void;
    onError?: (error: Error) => void;
}

export type DictationLevelListener = (level: number) => void;

export interface DictationAudioSource {
    start: (stream?: MediaStream) => Promise<boolean>;
    detachStream: () => MediaStream | undefined;
    stop: () => Promise<void>;
    subscribeLevel: (listener: DictationLevelListener) => () => void;
}

const OUTPUT_RATE = 16000;
const CHUNK_SAMPLES = OUTPUT_RATE;

const STALL_CHECK_MS = 200;
const STALL_AFTER_MS = 600;
const MAX_SESSION_RECOVERIES = 3;

const getAudioContextCtor = (): typeof AudioContext | null => {
    if (typeof window === 'undefined') {
        return null;
    }
    const win = window as typeof window & { webkitAudioContext?: typeof AudioContext };
    return win.AudioContext || win.webkitAudioContext || null;
};

const floatToInt16 = (sample: number): number => {
    const clamped = Math.max(-1, Math.min(1, sample));
    return clamped < 0 ? Math.round(clamped * 0x8000) : Math.round(clamped * 0x7fff);
};

const resampleToPcm16 = (input: Float32Array, inputRate: number, outputRate: number): Int16Array => {
    if (input.length === 0) {
        return new Int16Array(0);
    }
    if (inputRate === outputRate) {
        const out = new Int16Array(input.length);
        for (let i = 0; i < input.length; i++) {
            out[i] = floatToInt16(input[i]);
        }
        return out;
    }

    const ratio = inputRate / outputRate;
    const outputLength = Math.max(1, Math.round(input.length / ratio));
    const out = new Int16Array(outputLength);
    for (let i = 0; i < outputLength; i++) {
        const sourceIndex = i * ratio;
        const i0 = Math.floor(sourceIndex);
        const i1 = Math.min(input.length - 1, i0 + 1);
        const frac = sourceIndex - i0;
        out[i] = floatToInt16(input[i0] * (1 - frac) + input[i1] * frac);
    }
    return out;
};

const concatInt16 = (a: Int16Array, b: Int16Array): Int16Array => {
    if (a.length === 0) {
        return b;
    }
    if (b.length === 0) {
        return a;
    }
    const out = new Int16Array(a.length + b.length);
    out.set(a, 0);
    out.set(b, a.length);
    return out;
};

export const int16ToBase64 = (pcm: Int16Array): string => {
    const bytes = new Uint8Array(pcm.buffer, pcm.byteOffset, pcm.byteLength);
    let binary = '';
    for (let i = 0; i < bytes.length; i++) {
        binary += String.fromCharCode(bytes[i]);
    }
    return btoa(binary);
};

interface CaptureGraph {
    stream: MediaStream | null;
    context: AudioContext | null;
    source: MediaStreamAudioSourceNode | null;
    processor: ScriptProcessorNode | null;
    gain: GainNode | null;
    started: boolean;
    rescue?: SilenceRescue;
    lastAudioAt: number;
    watchdog: (() => void) | null;
}

const emptyGraph = (): CaptureGraph => ({
    stream: null,
    context: null,
    source: null,
    processor: null,
    gain: null,
    started: false,
    lastAudioAt: 0,
    watchdog: null,
});

const safeDisconnect = (node: AudioNode | null): void => {
    if (!node) {
        return;
    }
    try {
        node.disconnect();
    } catch {
        // no-op
    }
};

export const isDictationCaptureSupported = (): boolean => {
    if (typeof navigator === 'undefined' || typeof window === 'undefined') {
        return false;
    }
    if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== 'function') {
        return false;
    }
    return getAudioContextCtor() !== null;
};

export function useDictationAudioSource(config: DictationAudioSourceConfig): DictationAudioSource {
    const levelListenersRef = useRef(new Set<DictationLevelListener>());
    const emitLevel = useCallback((level: number) => {
        for (const listener of levelListenersRef.current) {
            listener(level);
        }
    }, []);
    const subscribeLevel = useCallback((listener: DictationLevelListener) => {
        levelListenersRef.current.add(listener);
        return () => {
            levelListenersRef.current.delete(listener);
        };
    }, []);

    const onPcmSegmentRef = useRef(config.onPcmSegment);
    const frameRef = useRef(config.onFrame);
    frameRef.current = config.onFrame;
    const onErrorRef = useRef(config.onError);
    useEffect(() => {
        onPcmSegmentRef.current = config.onPcmSegment;
        onErrorRef.current = config.onError;
    }, [config.onPcmSegment, config.onError]);

    const graphRef = useRef<CaptureGraph>(emptyGraph());
    const pendingRef = useRef<Int16Array>(new Int16Array(0));
    const releaseHoldRef = useRef<(() => void) | null>(null);
    const userActiveRef = useRef(false);
    const recoveringRef = useRef(false);
    const recoveriesRef = useRef(0);

    const teardownGraph = useCallback((graph: CaptureGraph) => {
        graph.started = false;
        graph.rescue?.stop();
        if (graph.watchdog) {
            graph.watchdog();
            graph.watchdog = null;
        }
        if (graph.processor) {
            try {
                graph.processor.onaudioprocess = null;
            } catch {
                // no-op
            }
        }
        safeDisconnect(graph.processor);
        safeDisconnect(graph.source);
        safeDisconnect(graph.gain);
        stopTracks(graph.stream);
        if (graph.context) {
            void graph.context.close().catch(() => undefined);
        }
    }, []);

    const recoverRef = useRef<(stalled: CaptureGraph) => void>(() => {});

    const failCapture = useCallback((error: Error) => {
        userActiveRef.current = false;
        releaseHoldRef.current?.();
        releaseHoldRef.current = null;
        const graph = graphRef.current;
        graphRef.current = emptyGraph();
        teardownGraph(graph);
        emitLevel(0);
        onErrorRef.current?.(error);
    }, [emitLevel, teardownGraph]);

    const startOnce = useCallback(async (existing?: MediaStream): Promise<'ok' | 'cancelled'> => {
        const AudioContextCtor = getAudioContextCtor();
        if (!AudioContextCtor) {
            throw new Error('AudioContext unavailable');
        }

        const context = new AudioContextCtor();
        const graph = emptyGraph();
        graph.context = context;
        graphRef.current = graph;
        try {
            const resumed = context.state === 'suspended'
                ? context.resume().catch(() => undefined)
                : Promise.resolve();
            const acquired = (existing ? Promise.resolve(existing) : openMicrophone()).then((stream) => {
                graph.stream = stream;
                return stream;
            });
            const [stream] = await Promise.all([acquired, resumed]);
            if (!userActiveRef.current || graphRef.current !== graph) {
                stopTracks(stream);
                void context.close().catch(() => undefined);
                return 'cancelled';
            }

            const processor = context.createScriptProcessor(frameRef.current ? 1024 : 4096, 1, 1);
            const gain = context.createGain();
            gain.gain.value = 0;

            graph.processor = processor;
            graph.gain = gain;
            graph.started = true;
            graph.lastAudioAt = Date.now();
            const ended = () => {
                if (userActiveRef.current && graphRef.current === graph) {
                    void recoverRef.current(graph);
                }
            };
            const interrupted = () => {
                if (graph.started) onErrorRef.current?.(new Error('Microphone interrupted'));
            };
            const attach = (next: MediaStream | null) => {
                safeDisconnect(graph.source);
                graph.stream = next;
                graph.source = next && context.createMediaStreamSource(next);
                if (!next) return;
                for (const track of next.getTracks()) track.onended = ended;
                if (frameRef.current) {
                    for (const track of next.getAudioTracks()) track.onmute = interrupted;
                }
                graph.source?.connect(processor);
            };
            const rescue = rescueSilentMicrophone({ stream, sampleRate: context.sampleRate, onStream: attach, onLost: interrupted });
            graph.rescue = rescue;
            if (frameRef.current) {
                context.onstatechange = () => {
                    if (context.state !== 'running') interrupted();
                };
            }

            processor.onaudioprocess = (event) => {
                if (!graph.started) {
                    return;
                }
                graph.lastAudioAt = Date.now();
                const input = event.inputBuffer.getChannelData(0);
                rescue.hear(input);

                let sumSquares = 0;
                for (let i = 0; i < input.length; i++) {
                    sumSquares += input[i] * input[i];
                }
                const rms = Math.sqrt(sumSquares / Math.max(1, input.length));
                emitLevel(Math.min(1, Math.max(0, rms * 2)));

                const next = resampleToPcm16(input, context.sampleRate, OUTPUT_RATE);
                if (frameRef.current) {
                    frameRef.current(next);
                    return;
                }
                pendingRef.current = concatInt16(pendingRef.current, next);

                while (pendingRef.current.length >= CHUNK_SAMPLES) {
                    const chunk = pendingRef.current.slice(0, CHUNK_SAMPLES);
                    pendingRef.current = pendingRef.current.slice(CHUNK_SAMPLES);
                    onPcmSegmentRef.current(int16ToBase64(chunk));
                }
            };

            attach(stream);
            processor.connect(gain);
            gain.connect(getClientPlatform() === 'ios' ? context.createMediaStreamDestination() : context.destination);
            releaseHoldRef.current ??= holdDictation();
            graph.watchdog = everyDelay(STALL_CHECK_MS, () => {
                if (!userActiveRef.current || graphRef.current !== graph || !graph.started) {
                    return;
                }
                if (globalThis.document?.hidden) {
                    return;
                }
                if (Date.now() - graph.lastAudioAt <= STALL_AFTER_MS) {
                    return;
                }
                void recoverRef.current(graph);
            });

            return 'ok';
        } catch (error) {
            const cancelled = !userActiveRef.current || graphRef.current !== graph;
            graph.started = false;
            stopTracks(graph.stream);
            if (graphRef.current === graph) {
                graphRef.current = emptyGraph();
            }
            void context.close().catch(() => undefined);
            if (cancelled) {
                return 'cancelled';
            }
            throw error instanceof Error ? error : new Error(String(error));
        }
    }, [emitLevel]);

    const recover = useCallback(async (stalled: CaptureGraph) => {
        if (recoveringRef.current || !userActiveRef.current || graphRef.current !== stalled) {
            return;
        }
        recoveringRef.current = true;
        try {
            recoveriesRef.current += 1;
            if (recoveriesRef.current > MAX_SESSION_RECOVERIES) {
                failCapture(new Error('Microphone capture keeps stalling'));
                return;
            }
            graphRef.current = emptyGraph();
            teardownGraph(stalled);
            emitLevel(0);
            await startOnce();
        } catch (error) {
            if (userActiveRef.current) {
                failCapture(error instanceof Error ? error : new Error(String(error)));
            }
        } finally {
            recoveringRef.current = false;
        }
    }, [emitLevel, failCapture, startOnce, teardownGraph]);

    useEffect(() => {
        recoverRef.current = recover;
    }, [recover]);

    const start = useCallback(async (existing?: MediaStream): Promise<boolean> => {
        if (graphRef.current.started || graphRef.current.context) {
            return false;
        }

        if (
            typeof navigator === 'undefined' ||
            !navigator.mediaDevices ||
            typeof navigator.mediaDevices.getUserMedia !== 'function'
        ) {
            throw new Error('Microphone capture is not supported in this environment');
        }

        userActiveRef.current = true;
        recoveriesRef.current = 0;
        pendingRef.current = new Int16Array(0);
        const outcome = await startOnce(existing);
        return outcome === 'ok';
    }, [startOnce]);

    const stop = useCallback(async () => {
        const graph = graphRef.current;
        graphRef.current = emptyGraph();
        userActiveRef.current = false;
        releaseHoldRef.current?.();
        releaseHoldRef.current = null;
        teardownGraph(graph);
        emitLevel(0);
        const pending = pendingRef.current;
        pendingRef.current = new Int16Array(0);
        if (pending.length > 0) {
            onPcmSegmentRef.current(int16ToBase64(pending));
        }
    }, [emitLevel, teardownGraph]);

    useEffect(() => {
        return () => {
            void stop().catch((err) => {
                onErrorRef.current?.(err instanceof Error ? err : new Error(String(err)));
            });
        };
    }, [stop]);

    return useMemo(
        () => ({
            detachStream: () => {
                const graph = graphRef.current;
                if (!graph.started || !graph.stream) return;
                const stream = graph.stream;
                graph.stream = null;
                return stream;
            },
            start: async (existing?: MediaStream) => {
                try {
                    const started = await start(existing);
                    if (!started && existing) stopTracks(existing);
                    return started;
                } catch (err) {
                    if (existing) stopTracks(existing);
                    const normalized = err instanceof Error ? err : new Error(String(err));
                    onErrorRef.current?.(normalized);
                    throw normalized;
                }
            },
            stop,
            subscribeLevel,
        }),
        [start, stop, subscribeLevel],
    );
}
