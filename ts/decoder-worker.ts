import { RPC, Transfer } from '../../worker/rpc';

import type { JxlDecodedImage, JxlOutputFormat, JxlProfileStep, JxlRestorationInfo, JxlWorkerConfig, JxlWorkerDecodeRequest, JxlWorkerLocal, JxlWorkerRemote } from './types';

type JxlExports = WebAssembly.Exports & {
	memory: WebAssembly.Memory;
	jxl_alloc(len: number, align: number): number;
	jxl_free(ptr: number, len: number, align: number): void;
	jxl_decode(inputPtr: number, inputLen: number, optionsPtr: number, optionsLen: number): number;
	jxl_free_result(resultPtr: number): void;
};

const RESULT_WORDS = 22;
const RESULT_BYTES = RESULT_WORDS * 4;
const OPTIONS_BYTES = 20;

let configuredWasmUrl: string | null = null;
let instancePromise: Promise<JxlExports> | null = null;

const methods: JxlWorkerRemote = {
	async configure(config: JxlWorkerConfig): Promise<void> {
		if(config.wasmUrl && config.wasmUrl != configuredWasmUrl) {
			configuredWasmUrl = config.wasmUrl;
			instancePromise = null;
		}
		await getInstance();
	},

	async decode(request: JxlWorkerDecodeRequest): Promise<JxlDecodedImage> {
		const profile = request.profile ? [] as JxlProfileStep[] : undefined;
		const totalStart = profileStart(profile);
		const instanceStart = profileStart(profile);
		const exports = await getInstance();
		profileStep(profile, 'worker.get-instance', instanceStart);
		const decoded = decodeWith(exports, request, profile);
		profileStep(profile, 'worker.total', totalStart);
		const transfer = decoded.restoration.epfSigma.byteLength ? [decoded.pixels, decoded.restoration.epfSigma] : [decoded.pixels];
		return new Transfer(decoded, transfer) as unknown as JxlDecodedImage;
	},
};

new RPC<JxlWorkerRemote, JxlWorkerLocal>(methods, self as unknown as Worker);

async function getInstance(): Promise<JxlExports> {
	if(instancePromise) return instancePromise;
	instancePromise = instantiateWasm(configuredWasmUrl ?? defaultWasmUrl());
	return instancePromise;
}

function defaultWasmUrl(): string {
	const workerUrl = (self as unknown as { location?: Location }).location?.href ?? '';
	return new URL('jxl-decoder.wasm', workerUrl || undefined).href;
}

async function instantiateWasm(url: string): Promise<JxlExports> {
	let result: WebAssembly.WebAssemblyInstantiatedSource;
	const imports: WebAssembly.Imports = { env: { jxl_now_ms: () => performance.now() } };
	try {
		result = await WebAssembly.instantiateStreaming(fetch(url), imports);
	} catch(_err) {
		const response = await fetch(url);
		if(!response.ok) throw new Error('JXL Wasm fetch failed: HTTP ' + response.status + ' for ' + url);
		result = await WebAssembly.instantiate(await response.arrayBuffer(), imports);
	}
	const exports = result.instance.exports as JxlExports;
	for(const name of ['memory', 'jxl_alloc', 'jxl_free', 'jxl_decode', 'jxl_free_result']) {
		if(!(name in exports)) throw new Error('JXL Wasm missing export: ' + name);
	}
	return exports;
}


function decodeWith(exports: JxlExports, request: JxlWorkerDecodeRequest, profile: JxlProfileStep[] | undefined): JxlDecodedImage {
	const totalStart = profileStart(profile);
	const input = new Uint8Array(request.bytes);
	let stepStart = profileStart(profile);
	const inputPtr = alloc(exports, input.byteLength, 1);
	profileStep(profile, 'wasm.alloc-input', stepStart, input.byteLength);
	let optionsPtr = 0;
	let resultPtr = 0;
	try {
		stepStart = profileStart(profile);
		new Uint8Array(exports.memory.buffer, inputPtr, input.byteLength).set(input);
		profileStep(profile, 'wasm.copy-input', stepStart, input.byteLength);
		stepStart = profileStart(profile);
		optionsPtr = alloc(exports, OPTIONS_BYTES, 4);
		writeOptions(exports.memory, optionsPtr, request);
		profileStep(profile, 'wasm.write-options', stepStart, OPTIONS_BYTES);
		stepStart = profileStart(profile);
		resultPtr = exports.jxl_decode(inputPtr, input.byteLength, optionsPtr, OPTIONS_BYTES);
		profileStep(profile, 'wasm.decode', stepStart);
		if(!resultPtr) throw new Error('JXL decode failed: out of memory before result allocation');
		stepStart = profileStart(profile);
		const result = readResult(exports.memory, resultPtr);
		profileStep(profile, 'wasm.read-result', stepStart, RESULT_BYTES);
		if(result.status != 0) throw new Error(jxlStatusMessage(result.status));
		stepStart = profileStart(profile);
		const pixels = new Uint8Array(exports.memory.buffer, result.pixelPtr, result.pixelLen).slice();
		profileStep(profile, 'wasm.copy-pixels', stepStart, result.pixelLen);
		stepStart = profileStart(profile);
		const epfSigma = result.epfSigmaPtr && result.epfSigmaLen ? new Uint8Array(exports.memory.buffer, result.epfSigmaPtr, result.epfSigmaLen).slice() : new Uint8Array(0);
		profileStep(profile, 'wasm.copy-epf-sigma', stepStart, result.epfSigmaLen);
		stepStart = profileStart(profile);
		const internalProfile = result.profilePtr && result.profileLen ? new Uint8Array(exports.memory.buffer, result.profilePtr, result.profileLen).slice() : new Uint8Array(0);
		profileStep(profile, 'wasm.copy-profile', stepStart, result.profileLen);
		appendInternalProfile(profile, internalProfile);
		result.restoration.epfSigma = epfSigma.buffer;
		const decoded: JxlDecodedImage = {
			id: request.id,
			epoch: request.epoch,
			format: request.output ?? 'rgba8',
			width: result.width,
			height: result.height,
			channels: result.channels,
			bitsPerSample: result.bitsPerSample,
			strideBytes: result.strideBytes,
			pixels: pixels.buffer,
			restoration: result.restoration,
			restorationApplied: request.applyRestoration !== false,
		};
		if(profile) decoded.profile = profile;
		profileStep(profile, 'worker.decode-with', totalStart);
		return decoded;
	} finally {
		const freeStart = profileStart(profile);
		if(resultPtr) exports.jxl_free_result(resultPtr);
		if(optionsPtr) exports.jxl_free(optionsPtr, OPTIONS_BYTES, 4);
		if(inputPtr) exports.jxl_free(inputPtr, input.byteLength, 1);
		profileStep(profile, 'wasm.free', freeStart);
	}
}

function profileStart(profile: JxlProfileStep[] | undefined): number {
	return profile ? performance.now() : 0;
}

function profileStep(profile: JxlProfileStep[] | undefined, name: string, start: number, bytes?: number): void {
	if(!profile) return;
	const step: JxlProfileStep = { name, ms: performance.now() - start };
	if(bytes !== undefined) step.bytes = bytes;
	profile.push(step);
}

function jxlStatusMessage(status: number): string {
	switch(status) {
		case 1: return 'JXL decode failed: invalid options';
		case 2: return 'JXL decode failed: unsupported output format';
		case 3: return 'JXL decode failed: image too large';
		case 4: return 'JXL decode failed: animation is not supported';
		case 5: return 'JXL decode failed';
		case 6: return 'JXL decode failed: out of memory';
		default: return 'JXL decode failed with status ' + status;
	}
}

function alloc(exports: JxlExports, len: number, align: number): number {
	const ptr = exports.jxl_alloc(len, align);
	if(!ptr) throw new Error('JXL Wasm allocation failed for ' + len + ' bytes');
	return ptr;
}

function writeOptions(memory: WebAssembly.Memory, ptr: number, options: JxlWorkerDecodeRequest): void {
	const view = new DataView(memory.buffer, ptr, OPTIONS_BYTES);
	view.setUint32(0, outputFormatCode(options.output ?? 'rgba8'), true);
	view.setUint32(4, options.maxPixels ?? 4096 * 4096, true);
	view.setUint32(8, options.allowAnimation ? 1 : 0, true);
	view.setUint32(12, options.applyRestoration === false ? 0 : 1, true);
	view.setUint32(16, options.profile ? 1 : 0, true);
}

function outputFormatCode(format: JxlOutputFormat): number {
	switch(format) {
		case 'rgba8': return 0;
		case 'rgba16': return 1;
		case 'rgba16f': return 2;
		case 'xyb-f32': return 3;
	}
}

function readResult(memory: WebAssembly.Memory, ptr: number): {
	status: number;
	width: number;
	height: number;
	channels: number;
	bitsPerSample: number;
	strideBytes: number;
	pixelPtr: number;
	pixelLen: number;
	epfSigmaPtr: number;
	epfSigmaLen: number;
	profilePtr: number;
	profileLen: number;
	restoration: JxlRestorationInfo;
} {
	const view = new DataView(memory.buffer, ptr, RESULT_BYTES);
	return {
		status: view.getUint32(0, true),
		width: view.getUint32(4, true),
		height: view.getUint32(8, true),
		channels: view.getUint32(12, true),
		bitsPerSample: view.getUint32(16, true),
		strideBytes: view.getUint32(20, true),
		pixelPtr: view.getUint32(24, true),
		pixelLen: view.getUint32(28, true),
		epfSigmaPtr: view.getUint32(32, true),
		epfSigmaLen: view.getUint32(36, true),
		profilePtr: view.getUint32(80, true),
		profileLen: view.getUint32(84, true),
		restoration: {
			gaborish: (view.getUint32(40, true) & 1) != 0,
			epfIters: view.getUint32(44, true),
			blockColumns: view.getUint32(48, true),
			blockRows: view.getUint32(52, true),
			gaborishWeights: {
				xWeight1: view.getFloat32(56, true),
				xWeight2: view.getFloat32(60, true),
				yWeight1: view.getFloat32(64, true),
				yWeight2: view.getFloat32(68, true),
				bWeight1: view.getFloat32(72, true),
				bWeight2: view.getFloat32(76, true),
			},
			epfSigma: new ArrayBuffer(0),
		},
	};
}

function appendInternalProfile(profile: JxlProfileStep[] | undefined, bytes: Uint8Array): void {
	if(!profile || bytes.byteLength == 0) return;
	const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
	for(let offset = 0; offset + 8 <= bytes.byteLength; offset += 8) {
		const id = view.getUint32(offset, true);
		const ms = view.getFloat32(offset + 4, true);
		profile.push({ name: 'jxl.' + internalProfileName(id), ms });
	}
}

function internalProfileName(id: number): string {
	switch(id) {
		case 1: return 'container';
		case 2: return 'image-header';
		case 3: return 'frame-header';
		case 4: return 'toc';
		case 5: return 'lf-global';
		case 6: return 'allocate-buffers';
		case 7: return 'dc-groups';
		case 8: return 'adaptive-dc-smoothing';
		case 9: return 'ac-global';
		case 10: return 'ac-groups';
		case 11: return 'modular-groups';
		case 12: return 'cpu-restoration';
		case 13: return 'pack-xyb-f32';
		case 14: return 'color-convert-rgba8';
		case 15: return 'pack-epf-sigma';
		case 16: return 'ac.setup';
		case 17: return 'ac.entropy';
		case 18: return 'ac.dequant';
		case 19: return 'ac.idct';
		case 20: return 'ac.write-planes';
		case 21: return 'ac.modular-extra';
		default: return 'step-' + id;
	}
}

