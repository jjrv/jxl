export type JxlOutputFormat = 'rgba8' | 'rgba16' | 'rgba16f' | 'xyb-f32';

export interface JxlDecodeOptions {
	output?: JxlOutputFormat;
	maxPixels?: number;
	allowAnimation?: boolean;
	applyRestoration?: boolean;
	profile?: boolean;
}

export interface JxlProfileStep {
	name: string;
	ms: number;
	bytes?: number;
}

export interface JxlGaborishWeights {
	xWeight1: number;
	xWeight2: number;
	yWeight1: number;
	yWeight2: number;
	bWeight1: number;
	bWeight2: number;
}

export interface JxlRestorationInfo {
	gaborish: boolean;
	epfIters: number;
	blockColumns: number;
	blockRows: number;
	gaborishWeights: JxlGaborishWeights;
	epfSigma: ArrayBuffer;
}

export interface JxlWorkerConfig {
	wasmUrl?: string;
}

export interface JxlWorkerDecodeRequest extends JxlDecodeOptions {
	id: number;
	epoch: number;
	bytes: ArrayBuffer;
}

export interface JxlDecodedImage {
	id: number;
	epoch: number;
	format: JxlOutputFormat;
	width: number;
	height: number;
	channels: number;
	bitsPerSample: number;
	strideBytes: number;
	pixels: ArrayBuffer;
	restoration: JxlRestorationInfo;
	restorationApplied: boolean;
	profile?: JxlProfileStep[];
}

export interface JxlWorkerRemote {
	[name: string]: (...args: any[]) => unknown;
	configure(config: JxlWorkerConfig): Promise<void>;
	decode(request: JxlWorkerDecodeRequest): Promise<JxlDecodedImage>;
}

export interface JxlWorkerLocal {
	[name: string]: (...args: any[]) => unknown;
}
