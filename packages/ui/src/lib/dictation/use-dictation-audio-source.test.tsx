import { afterEach, beforeEach, expect, test } from 'bun:test';
import { Window } from 'happy-dom';
import React, { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';

import { waitAtMost } from '../timing/waitAtMost';

const holdCalls: string[] = [];
// Capacitor reads this once, when it loads.
Object.assign(globalThis, {
    Capacitor: {
        PluginHeaders: [{ name: 'DictationHold', methods: [{ name: 'hold', rtype: 'promise' }, { name: 'release', rtype: 'promise' }] }],
        nativePromise: async (_plugin: string, method: string) => { holdCalls.push(method); },
    },
});

const { holdDictation } = await import('./dictationHold');
const { useDictationAudioSource } = await import('./use-dictation-audio-source');
type DictationAudioSource = import('./use-dictation-audio-source').DictationAudioSource;

const node = () => ({ connect: () => {}, disconnect: () => {} });

// Records what start() does synchronously, inside the click that called it.
const events: string[] = [];
// Where the end of the graph was connected.
const connections: string[] = [];
let closeResult: Promise<void> = Promise.resolve();

let processorCount = 0;
let audioFromProcessor = 1;
let resolveSecondGraph: (() => void) | null = null;
let secondGraphRendered: Promise<void> = Promise.resolve();

class FakeAudioContext {
    state = 'suspended';
    sampleRate = 48_000;
    destination = { ...node(), name: 'speaker' };
    constructor() {
        events.push('context');
    }
    resume() {
        events.push('resume');
        this.state = 'running';
        return Promise.resolve();
    }
    close() {
        events.push('close');
        return closeResult;
    }
    createMediaStreamSource() {
        return node();
    }
    createScriptProcessor() {
        events.push('processor');
        const index = processorCount++;
        const self = { ...node() };
        let handler: ((event: unknown) => void) | null = null;
        Object.defineProperty(self, 'onaudioprocess', {
            configurable: true,
            get: () => handler,
            set(fn: ((event: unknown) => void) | null) {
                handler = fn;
                if (fn && index === 1) resolveSecondGraph?.();
                if (fn && index >= audioFromProcessor) {
                    fn({ inputBuffer: { getChannelData: () => new Float32Array(4096) } });
                }
            },
        });
        return self;
    }
    createGain() {
        return { ...node(), connect: (target: { name: string }) => connections.push(target.name), gain: { value: 1 } };
    }
    createMediaStreamDestination() {
        return { ...node(), name: 'stream' };
    }
}

let grantMicrophone: (() => void) | null = null;
const stoppedTracks: string[] = [];

const stream = () => {
    const tracks = [{ stop: () => stoppedTracks.push('track') }];
    return { getTracks: () => tracks, getAudioTracks: () => tracks };
};

let dom: Window;
let root: Root;
let audio: DictationAudioSource;

const Probe = () => {
    audio = useDictationAudioSource({ onPcmSegment: () => {} });
    return null;
};

beforeEach(async () => {
    events.length = 0;
    connections.length = 0;
    stoppedTracks.length = 0;
    processorCount = 0;
    audioFromProcessor = 1;
    closeResult = Promise.resolve();
    grantMicrophone = null;
    secondGraphRendered = new Promise<void>((resolve) => {
        resolveSecondGraph = resolve;
    });
    dom = new Window();
    Object.assign(dom, { AudioContext: FakeAudioContext });
    Object.assign(globalThis, { window: dom, document: dom.document, IS_REACT_ACT_ENVIRONMENT: true });
    Object.defineProperty(globalThis.navigator, 'mediaDevices', {
        configurable: true,
        value: {
            getUserMedia: () => {
                events.push('getUserMedia');
                return new Promise((resolve) => {
                    grantMicrophone = () => resolve(stream());
                    if (events.filter((event) => event === 'getUserMedia').length > 1) grantMicrophone();
                });
            },
        },
    });
    const host = document.createElement('div');
    document.body.append(host);
    root = createRoot(host);
    await act(async () => root.render(<Probe />));
});

afterEach(async () => {
    await act(async () => root.unmount());
    await dom.happyDOM.close();
});

test('creates and resumes the audio context in the click, before the microphone answers', async () => {
    const started = audio.start();

    expect(events).toEqual(['context', 'resume', 'getUserMedia']);

    grantMicrophone?.();
    expect(await started).toBe(true);
    expect(events).toContain('processor');
    await audio.stop();
});

test('releases a microphone that is granted after the capture was stopped', async () => {
    const started = audio.start();
    await audio.stop();

    grantMicrophone?.();
    expect(await started).toBe(false);

    expect(stoppedTracks).toEqual(['track']);
    expect(events).not.toContain('processor');
});

test('stopping does not wait for the audio context to close', async () => {
    const started = audio.start();
    grantMicrophone?.();
    expect(await started).toBe(true);
    let finishClose!: () => void;
    closeResult = new Promise((resolve) => {
        finishClose = resolve;
    });

    // stop() runs while close() is still pending. A stop() that waits for
    // close can only settle after close does, so the order shows it.
    const order: string[] = [];
    const stopped = audio.stop().then(() => order.push('stopped'));
    const closed = closeResult.then(() => order.push('closed'));
    expect(events).toContain('close');
    finishClose();
    await Promise.all([stopped, closed]);

    expect(order).toEqual(['stopped', 'closed']);
    expect(stoppedTracks).toEqual(['track']);
});

test('rebuilds the capture when the first graph stalls without an error', async () => {
    const started = audio.start();
    grantMicrophone?.();
    expect(await started).toBe(true);

    await waitAtMost(8000, secondGraphRendered);
    expect(events.filter((event) => event === 'context')).toHaveLength(2);

    await audio.stop();
});

test('reports an error when every rebuild stalls as well', async () => {
    const errors: Error[] = [];
    let firstError!: () => void;
    const failed = new Promise<void>((resolve) => {
        firstError = resolve;
    });
    const host = document.createElement('div');
    document.body.append(host);
    const errorRoot = createRoot(host);
    const Source = () => {
        audio = useDictationAudioSource({
            onPcmSegment: () => {},
            onError: (error) => {
                errors.push(error);
                firstError();
            },
        });
        return null;
    };
    await act(async () => errorRoot.render(<Source />));
    audioFromProcessor = Number.MAX_SAFE_INTEGER;

    const started = audio.start();
    grantMicrophone?.();
    expect(await started).toBe(true);

    await waitAtMost(12000, failed);
    expect(errors[0].message).toContain('stalling');

    await act(async () => errorRoot.unmount());
}, 15000);
test('holds an Android recording from the granted microphone until the last overlapping recording stops', async () => {
    Object.assign(window, { Capacitor: { getPlatform: () => 'android' } });
    const started = audio.start();
    expect(holdCalls).toEqual([]);
    grantMicrophone?.();
    await started;
    await Promise.resolve();
    expect(holdCalls).toEqual(['hold']);

    const releaseOther = holdDictation();
    await audio.stop();
    expect(holdCalls).toEqual(['hold']);
    releaseOther();
    await Promise.resolve();
    expect(holdCalls).toEqual(['hold', 'release']);
});

test('an iPhone recording never reaches the speaker, so leaving the app does not interrupt its context', async () => {
    Object.assign(window, { Capacitor: { getPlatform: () => 'ios' } });
    const started = audio.start();
    grantMicrophone?.();
    await started;
    expect(connections).toEqual(['stream']);
    await audio.stop();
});

test('keeps the Android hold through a rebuild and releases it on stop', async () => {
    Object.assign(window, { Capacitor: { getPlatform: () => 'android' } });
    const before = holdCalls.length;
    const started = audio.start();
    grantMicrophone?.();
    expect(await started).toBe(true);

    await waitAtMost(8000, secondGraphRendered);
    expect(holdCalls.slice(before)).toEqual(['hold']);
    await audio.stop();
    expect(holdCalls.slice(before)).toEqual(['hold', 'release']);
});
