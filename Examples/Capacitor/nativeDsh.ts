import { Capacitor, registerPlugin, type PluginListenerHandle } from '@capacitor/core';

export type DshJson = null | boolean | number | string | DshJson[] | { [key: string]: DshJson };
type DshObject = { [key: string]: DshJson };
type Session = { sessionId: string };
type Result = { value: DshJson };
type Approval = 'allowed-once' | 'rejected' | 'cancelled';

export type NativeDshEvent = {
    id: DshJson;
    method: string;
    params: DshJson;
};

interface NativeDshPlugin {
    start(): Promise<void>;
    subscribe(): Promise<void>;
    unsubscribe(): Promise<void>;
    list(): Promise<Result>;
    create(): Promise<Session>;
    resume(options: Session): Promise<Result>;
    history(options: Session & { offset?: number; limit?: number }): Promise<Result>;
    prompt(options: Session & { text: string }): Promise<Result>;
    approve(options: Session & { requestId: string | number; decision: Approval }): Promise<void>;
    cancel(options: Session): Promise<void>;
    addListener(event: 'dshEvent', listener: (event: NativeDshEvent) => void): Promise<PluginListenerHandle>;
    addListener(event: 'dshStreamEnded', listener: (event: { reason: 'closed' | 'interrupted' }) => void): Promise<PluginListenerHandle>;
}

export const nativeDsh = registerPlugin<NativeDshPlugin>('NativeDSH');

export function hasNativeDsh(): boolean {
    return Capacitor.getPlatform() === 'ios' && Capacitor.isPluginAvailable('NativeDSH');
}

function isObject(value: DshJson | undefined): value is DshObject {
    return typeof value === 'object' && value !== null && !Array.isArray(value);
}

export function nativeDshTextDelta(event: NativeDshEvent) {
    if (event.method !== 'session.assistant-stream' || !isObject(event.params)) return undefined;
    const { sessionId, frame } = event.params;
    if (typeof sessionId !== 'string' || !isObject(frame) || frame.type !== 'chunk') return undefined;
    const { attemptId, revision, index, chunk } = frame;
    if (typeof attemptId !== 'string' || typeof revision !== 'number' || !Number.isSafeInteger(revision)
        || typeof index !== 'number' || !Number.isSafeInteger(index) || !isObject(chunk)
        || chunk.type !== 'text-delta' || typeof chunk.text !== 'string') return undefined;
    return { sessionId, attemptId, revision, index, text: chunk.text };
}
