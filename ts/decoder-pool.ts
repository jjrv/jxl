import { RPC } from '../../worker/rpc';

import type { JxlDecodedImage, JxlDecodeOptions, JxlWorkerDecodeRequest, JxlWorkerLocal, JxlWorkerRemote } from './types';

export { type JxlDecodedImage, type JxlDecodeOptions, type JxlGaborishWeights, type JxlOutputFormat, type JxlProfileStep, type JxlRestorationInfo } from './types';

export const JXL_DECODER_WORKER_URL = './jxl/decoder-worker.js';
export const JXL_DECODER_WASM_URL = 'jxl-decoder.wasm';

export interface JxlDecoderPoolOptions {
	workerUrl?: string;
	wasmUrl?: string;
	size?: number;
	maxQueue?: number;
	transferInput?: boolean;
}

export interface JxlDecodeJobOptions extends JxlDecodeOptions {
	epoch?: number;
	signal?: AbortSignal;
	transferInput?: boolean;
	dropStale?: boolean;
}

interface WorkerSlot {
	worker: Worker;
	rpc: RPC<JxlWorkerLocal, JxlWorkerRemote>;
	ready: Promise<void>;
	busy: boolean;
}

interface QueueItem {
	request: JxlWorkerDecodeRequest;
	transfer: Transferable[];
	dropStale: boolean;
	resolve: (image: JxlDecodedImage) => void;
	reject: (err: Error) => void;
	signal?: AbortSignal;
	onAbort?: () => void;
}

export class JxlDecoderPool {
	private slots: WorkerSlot[] = [];
	private queue: QueueItem[] = [];
	private maxQueue: number;
	private transferInput: boolean;
	private nextId = 1;
	private epoch = 0;
	private disposed = false;

	constructor(options: JxlDecoderPoolOptions = {}) {
		const size = options.size ?? defaultWorkerCount();
		this.maxQueue = options.maxQueue ?? Math.max(8, size * 8);
		this.transferInput = options.transferInput ?? false;
		const workerUrl = options.workerUrl ?? JXL_DECODER_WORKER_URL;
		const wasmUrl = options.wasmUrl ?? JXL_DECODER_WASM_URL;
		for(let i = 0; i < size; i++) {
			const worker = new Worker(workerUrl);
			const rpc = new RPC<JxlWorkerLocal, JxlWorkerRemote>({} as JxlWorkerLocal, worker);
			const ready = rpc.whenReady.then(() => rpc.call('configure', [{ wasmUrl }]));
			this.slots.push({ worker, rpc, ready, busy: false });
		}
	}

	currentEpoch(): number {
		return this.epoch;
	}

	bumpEpoch(): number {
		this.epoch++;
		this.dropQueuedStale();
		return this.epoch;
	}

	decode(input: ArrayBuffer | ArrayBufferView, options: JxlDecodeJobOptions = {}): Promise<JxlDecodedImage> {
		if(this.disposed) return Promise.reject(new Error('JXL decoder pool is disposed'));
		if(options.signal?.aborted) return Promise.reject(abortError());
		if(this.queue.length >= this.maxQueue) return Promise.reject(new Error('JXL decode queue is full'));

		const transferInput = options.transferInput ?? this.transferInput;
		const bytes = toArrayBuffer(input, transferInput);
		const request: JxlWorkerDecodeRequest = {
			id: this.nextId++,
			epoch: options.epoch ?? this.epoch,
			bytes,
			output: options.output ?? 'rgba8',
			maxPixels: options.maxPixels,
			allowAnimation: options.allowAnimation,
			applyRestoration: options.applyRestoration,
			profile: options.profile,
		};
		const transfer = transferInput ? [bytes] : [];

		return new Promise((resolve, reject) => {
			const item: QueueItem = {
				request,
				transfer,
				dropStale: options.dropStale !== false,
				resolve,
				reject,
				signal: options.signal,
			};
			if(options.signal) {
				item.onAbort = () => {
					const index = this.queue.indexOf(item);
					if(index >= 0) this.queue.splice(index, 1);
					reject(abortError());
				};
				options.signal.addEventListener('abort', item.onAbort, { once: true });
			}
			this.queue.push(item);
			this.pump();
		});
	}

	dispose(): void {
		if(this.disposed) return;
		this.disposed = true;
		const err = new Error('JXL decoder pool disposed');
		for(const item of this.queue.splice(0)) {
			this.detachAbort(item);
			item.reject(err);
		}
		for(const slot of this.slots) slot.worker.terminate();
		this.slots = [];
	}

	private pump(): void {
		if(this.disposed) return;
		for(const slot of this.slots) {
			if(slot.busy) continue;
			const item = this.queue.shift();
			if(!item) return;
			if(item.signal?.aborted) {
				this.detachAbort(item);
				item.reject(abortError());
				continue;
			}
			if(item.dropStale && item.request.epoch != this.epoch) {
				this.detachAbort(item);
				item.reject(staleError());
				continue;
			}
			slot.busy = true;
			slot.ready.then(() => slot.rpc.call('decode', [item.request], item.transfer)).then((image) => {
				this.detachAbort(item);
				if(item.dropStale && image.epoch != this.epoch) item.reject(staleError());
				else item.resolve(image);
			}, (err) => {
				this.detachAbort(item);
				item.reject(err instanceof Error ? err : new Error(String(err)));
			}).finally(() => {
				slot.busy = false;
				this.pump();
			});
		}
	}

	private dropQueuedStale(): void {
		for(let i = 0; i < this.queue.length; ) {
			const item = this.queue[i];
			if(item.dropStale && item.request.epoch != this.epoch) {
				this.queue.splice(i, 1);
				this.detachAbort(item);
				item.reject(staleError());
			} else {
				i++;
			}
		}
	}

	private detachAbort(item: QueueItem): void {
		if(item.signal && item.onAbort) item.signal.removeEventListener('abort', item.onAbort);
		item.onAbort = undefined;
	}
}

function defaultWorkerCount(): number {
	const nav = typeof navigator == 'undefined' ? null : navigator;
	const cores = nav?.hardwareConcurrency || 4;
	const userAgent = nav?.userAgent || '';
	const mobile = /Android|iPhone|iPad|iPod|Mobile/i.test(userAgent);
	if(mobile) return 2;
	return Math.max(1, Math.min(cores - 1, 6));
}

function toArrayBuffer(input: ArrayBuffer | ArrayBufferView, transferInput: boolean): ArrayBuffer {
	if(input instanceof ArrayBuffer) return transferInput ? input : input.slice(0);
	const view = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
	if(transferInput && input.buffer instanceof ArrayBuffer && input.byteOffset == 0 && input.byteLength == input.buffer.byteLength) return input.buffer;
	const copy = new Uint8Array(view.byteLength);
	copy.set(view);
	return copy.buffer;
}

function abortError(): Error {
	try { return new DOMException('JXL decode aborted', 'AbortError') as Error; }
	catch { return new Error('JXL decode aborted'); }
}

function staleError(): Error {
	return new Error('JXL decode result is stale');
}
