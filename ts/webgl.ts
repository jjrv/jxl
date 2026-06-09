import { throwError } from '../../error';
import { createProgram } from '../../gfx/gl';

import type { JxlDecodedImage, JxlGaborishWeights, JxlProfileStep } from './types';

export interface JxlGpuImage {
	texture: WebGLTexture;
	width: number;
	height: number;
	format: 'rgba8';
}

export interface JxlXybRenderOptions {
	flipY?: boolean;
	target?: WebGLTexture;
	applyGaborish?: boolean | JxlGaborishWeights;
	applyEPF?: boolean;
	onProfile?: (step: JxlProfileStep) => void;
}

type UniformMap = Record<string, WebGLUniformLocation>;

interface ProgramWithUniforms<T extends UniformMap> {
	program: WebGLProgram;
	uniforms: T;
}

type EpfProgram = ProgramWithUniforms<{
	source: WebGLUniformLocation;
	sigma: WebGLUniformLocation;
	size: WebGLUniformLocation;
	blockSize: WebGLUniformLocation;
}>;

interface PlanarTextures {
	x: WebGLTexture;
	y: WebGLTexture;
	b: WebGLTexture;
	a: WebGLTexture;
}

type PlanarProgram = ProgramWithUniforms<{
	planeX: WebGLUniformLocation;
	planeY: WebGLUniformLocation;
	planeB: WebGLUniformLocation;
	planeA: WebGLUniformLocation;
	size: WebGLUniformLocation;
}>;

const VERT_SRC = `#version 300 es
precision highp float;

const vec2 POSITIONS[3] = vec2[3](
	vec2(-1.0, -1.0),
	vec2(3.0, -1.0),
	vec2(-1.0, 3.0)
);

void main() {
	gl_Position = vec4(POSITIONS[gl_VertexID], 0.0, 1.0);
}
`;

const GABORISH_FRAG_SRC = `#version 300 es
precision highp float;

uniform sampler2D uPlaneX;
uniform sampler2D uPlaneY;
uniform sampler2D uPlaneB;
uniform sampler2D uPlaneA;
uniform ivec2 uSize;
uniform vec3 uWeight1;
uniform vec3 uWeight2;

out vec4 outColor;

vec4 fetchXYBA(ivec2 coord) {
	ivec2 clamped = clamp(coord, ivec2(0), uSize - ivec2(1));
	return vec4(
		texelFetch(uPlaneX, clamped, 0).r,
		texelFetch(uPlaneY, clamped, 0).r,
		texelFetch(uPlaneB, clamped, 0).r,
		texelFetch(uPlaneA, clamped, 0).r
	);
}

void main() {
	ivec2 coord = ivec2(gl_FragCoord.xy);
	vec4 center = fetchXYBA(coord);
	vec3 div = vec3(1.0) + 4.0 * (uWeight1 + uWeight2);
	vec3 w0 = vec3(1.0) / div;
	vec3 w1 = uWeight1 / div;
	vec3 w2 = uWeight2 / div;
	vec3 cross = fetchXYBA(coord + ivec2(-1, 0)).xyz +
		fetchXYBA(coord + ivec2(1, 0)).xyz +
		fetchXYBA(coord + ivec2(0, -1)).xyz +
		fetchXYBA(coord + ivec2(0, 1)).xyz;
	vec3 diagonals = fetchXYBA(coord + ivec2(-1, -1)).xyz +
		fetchXYBA(coord + ivec2(1, -1)).xyz +
		fetchXYBA(coord + ivec2(-1, 1)).xyz +
		fetchXYBA(coord + ivec2(1, 1)).xyz;
	outColor = vec4(center.xyz * w0 + cross * w1 + diagonals * w2, center.a);
}
`;

const PLANAR_PACK_FRAG_SRC = `#version 300 es
precision highp float;

uniform sampler2D uPlaneX;
uniform sampler2D uPlaneY;
uniform sampler2D uPlaneB;
uniform sampler2D uPlaneA;
uniform ivec2 uSize;

out vec4 outColor;

void main() {
	ivec2 coord = min(ivec2(gl_FragCoord.xy), uSize - ivec2(1));
	outColor = vec4(
		texelFetch(uPlaneX, coord, 0).r,
		texelFetch(uPlaneY, coord, 0).r,
		texelFetch(uPlaneB, coord, 0).r,
		texelFetch(uPlaneA, coord, 0).r
	);
}
`;

const EPF_COMMON_SRC = `
uniform sampler2D uSource;
uniform sampler2D uSigma;
uniform ivec2 uSize;
uniform ivec2 uBlockSize;

out vec4 outColor;

const float kMinSigma = -3.9052429175126996747;
const vec3 kChannelScale = vec3(40.0, 5.0, 3.5);

vec4 fetchXYBA(ivec2 coord) {
	return texelFetch(uSource, clamp(coord, ivec2(0), uSize - ivec2(1)), 0);
}

float sigmaAt(ivec2 coord) {
	ivec2 blockCoord = min(coord / 8, uBlockSize - ivec2(1));
	return texelFetch(uSigma, blockCoord, 0).r;
}

float scaledAbs(vec3 value) {
	return dot(abs(value), kChannelScale);
}

float sadMul(ivec2 coord, float sm) {
	bool border = coord.y % 8 == 0 || coord.y % 8 == 7 || coord.x % 8 == 0 || coord.x % 8 == 7;
	return border ? sm * (2.0 / 3.0) : sm;
}

float epfWeight(float sad, float invSigma) {
	return max(sad * invSigma + 1.0, 0.0);
}
`;

const EPF1_FRAG_SRC = `#version 300 es
precision highp float;
${EPF_COMMON_SRC}

void main() {
	ivec2 coord = ivec2(gl_FragCoord.xy);
	vec4 center = fetchXYBA(coord);
	float sigma = sigmaAt(coord);
	if(sigma < kMinSigma) {
		outColor = center;
		return;
	}

	vec3 p20 = fetchXYBA(coord + ivec2(0, -2)).xyz;
	vec3 p21 = fetchXYBA(coord + ivec2(0, -1)).xyz;
	vec3 p11 = fetchXYBA(coord + ivec2(-1, -1)).xyz;
	vec3 p31 = fetchXYBA(coord + ivec2(1, -1)).xyz;
	vec3 p02 = fetchXYBA(coord + ivec2(-2, 0)).xyz;
	vec3 p12 = fetchXYBA(coord + ivec2(-1, 0)).xyz;
	vec3 p22 = center.xyz;
	vec3 p32 = fetchXYBA(coord + ivec2(1, 0)).xyz;
	vec3 p42 = fetchXYBA(coord + ivec2(2, 0)).xyz;
	vec3 p13 = fetchXYBA(coord + ivec2(-1, 1)).xyz;
	vec3 p23 = fetchXYBA(coord + ivec2(0, 1)).xyz;
	vec3 p33 = fetchXYBA(coord + ivec2(1, 1)).xyz;
	vec3 p24 = fetchXYBA(coord + ivec2(0, 2)).xyz;

	float sad0 = scaledAbs(p20 - p21);
	float sad1 = scaledAbs(p11 - p21);
	float sad2 = scaledAbs(p31 - p21);
	sad1 += scaledAbs(p02 - p12);
	sad0 += scaledAbs(p11 - p12);
	float t0 = scaledAbs(p12 - p22);
	sad1 += t0;
	sad2 += t0;
	float t1 = scaledAbs(p22 - p21);
	float sad3 = t1;
	sad0 += t1;
	sad0 += scaledAbs(p31 - p32);
	float t2 = scaledAbs(p22 - p32);
	sad1 += t2;
	sad2 += t2;
	sad2 += scaledAbs(p42 - p32);
	sad3 += scaledAbs(p13 - p12);
	float t3 = scaledAbs(p22 - p23);
	sad0 += t3;
	sad3 += t3;
	sad1 += scaledAbs(p13 - p23);
	sad2 += scaledAbs(p33 - p23);
	sad3 += scaledAbs(p33 - p32);
	sad3 += scaledAbs(p24 - p23);

	float invSigma = sigma * sadMul(coord, 1.65);
	vec4 weights = vec4(
		epfWeight(sad0, invSigma),
		epfWeight(sad1, invSigma),
		epfWeight(sad2, invSigma),
		epfWeight(sad3, invSigma)
	);
	float totalWeight = 1.0 + weights.x + weights.y + weights.z + weights.w;
	vec3 accum = center.xyz +
		weights.x * fetchXYBA(coord + ivec2(0, -1)).xyz +
		weights.y * fetchXYBA(coord + ivec2(-1, 0)).xyz +
		weights.z * fetchXYBA(coord + ivec2(1, 0)).xyz +
		weights.w * fetchXYBA(coord + ivec2(0, 1)).xyz;
	outColor = vec4(accum / totalWeight, center.a);
}
`;

const EPF2_FRAG_SRC = `#version 300 es
precision highp float;
${EPF_COMMON_SRC}

void main() {
	ivec2 coord = ivec2(gl_FragCoord.xy);
	vec4 center = fetchXYBA(coord);
	float sigma = sigmaAt(coord);
	if(sigma < kMinSigma) {
		outColor = center;
		return;
	}

	vec3 north = fetchXYBA(coord + ivec2(0, -1)).xyz;
	vec3 west = fetchXYBA(coord + ivec2(-1, 0)).xyz;
	vec3 east = fetchXYBA(coord + ivec2(1, 0)).xyz;
	vec3 south = fetchXYBA(coord + ivec2(0, 1)).xyz;
	float invSigma = sigma * sadMul(coord, 6.5 * 1.65);
	vec4 weights = vec4(
		epfWeight(scaledAbs(north - center.xyz), invSigma),
		epfWeight(scaledAbs(west - center.xyz), invSigma),
		epfWeight(scaledAbs(east - center.xyz), invSigma),
		epfWeight(scaledAbs(south - center.xyz), invSigma)
	);
	float totalWeight = 1.0 + weights.x + weights.y + weights.z + weights.w;
	vec3 accum = center.xyz + weights.x * north + weights.y * west + weights.z * east + weights.w * south;
	outColor = vec4(accum / totalWeight, center.a);
}
`;

const COLOR_FRAG_SRC = `#version 300 es
precision highp float;

uniform sampler2D uSource;
uniform ivec2 uSize;
uniform bool uFlipY;

out vec4 outColor;

vec3 xybToRgb(float x, float y, float b) {
	const float kOpsinBias = 0.0037930732552754493;
	const float kOpsinBiasCbrt = -0.15595420054924863;

	float gammaR = x + y - kOpsinBiasCbrt;
	float gammaG = y - x - kOpsinBiasCbrt;
	float gammaB = b - kOpsinBiasCbrt;

	float mixedR = gammaR * gammaR * gammaR - kOpsinBias;
	float mixedG = gammaG * gammaG * gammaG - kOpsinBias;
	float mixedB = gammaB * gammaB * gammaB - kOpsinBias;

	return vec3(
		11.031566901960783 * mixedR + -9.866943921568629 * mixedG + -0.16462299647058826 * mixedB,
		-3.254147380392157 * mixedR + 4.418770392156863 * mixedG + -0.16462299647058826 * mixedB,
		-3.6588512862745097 * mixedR + 2.7129230470588235 * mixedG + 1.9459282392156863 * mixedB
	);
}

float linearToSrgb(float value) {
	float absValue = abs(value);
	float signValue = value < 0.0 ? -1.0 : 1.0;
	if(absValue <= 0.0031308) return signValue * absValue * 12.92;
	return signValue * (1.055 * pow(absValue, 1.0 / 2.4) - 0.055);
}

void main() {
	ivec2 coord = ivec2(gl_FragCoord.xy);
	int sourceY = uFlipY ? (uSize.y - 1 - coord.y) : coord.y;
	vec4 xyba = texelFetch(uSource, ivec2(coord.x, sourceY), 0);
	vec3 linearRgb = xybToRgb(xyba.x, xyba.y, xyba.z);
	vec3 srgb = vec3(
		linearToSrgb(linearRgb.r),
		linearToSrgb(linearRgb.g),
		linearToSrgb(linearRgb.b)
	);
	float alpha = clamp(xyba.a, 0.0, 1.0);
	outColor = vec4(clamp(srgb, 0.0, 1.0) * alpha, alpha);
}
`;

const COLOR_PLANAR_FRAG_SRC = `#version 300 es
precision highp float;

uniform sampler2D uPlaneX;
uniform sampler2D uPlaneY;
uniform sampler2D uPlaneB;
uniform sampler2D uPlaneA;
uniform ivec2 uSize;
uniform bool uFlipY;

out vec4 outColor;

vec3 xybToRgb(float x, float y, float b) {
	const float kOpsinBias = 0.0037930732552754493;
	const float kOpsinBiasCbrt = -0.15595420054924863;

	float gammaR = x + y - kOpsinBiasCbrt;
	float gammaG = y - x - kOpsinBiasCbrt;
	float gammaB = b - kOpsinBiasCbrt;

	float mixedR = gammaR * gammaR * gammaR - kOpsinBias;
	float mixedG = gammaG * gammaG * gammaG - kOpsinBias;
	float mixedB = gammaB * gammaB * gammaB - kOpsinBias;

	return vec3(
		11.031566901960783 * mixedR + -9.866943921568629 * mixedG + -0.16462299647058826 * mixedB,
		-3.254147380392157 * mixedR + 4.418770392156863 * mixedG + -0.16462299647058826 * mixedB,
		-3.6588512862745097 * mixedR + 2.7129230470588235 * mixedG + 1.9459282392156863 * mixedB
	);
}

float linearToSrgb(float value) {
	float absValue = abs(value);
	float signValue = value < 0.0 ? -1.0 : 1.0;
	if(absValue <= 0.0031308) return signValue * absValue * 12.92;
	return signValue * (1.055 * pow(absValue, 1.0 / 2.4) - 0.055);
}

void main() {
	ivec2 coord = ivec2(gl_FragCoord.xy);
	int sourceY = uFlipY ? (uSize.y - 1 - coord.y) : coord.y;
	ivec2 sourceCoord = ivec2(coord.x, sourceY);
	vec4 xyba = vec4(
		texelFetch(uPlaneX, sourceCoord, 0).r,
		texelFetch(uPlaneY, sourceCoord, 0).r,
		texelFetch(uPlaneB, sourceCoord, 0).r,
		texelFetch(uPlaneA, sourceCoord, 0).r
	);
	vec3 linearRgb = xybToRgb(xyba.x, xyba.y, xyba.z);
	vec3 srgb = vec3(
		linearToSrgb(linearRgb.r),
		linearToSrgb(linearRgb.g),
		linearToSrgb(linearRgb.b)
	);
	float alpha = clamp(xyba.a, 0.0, 1.0);
	outColor = vec4(clamp(srgb, 0.0, 1.0) * alpha, alpha);
}
`;

export class JxlXybWebGLConverter {
	private framebuffer: WebGLFramebuffer;
	private vao: WebGLVertexArrayObject;
	private color: ProgramWithUniforms<{ source: WebGLUniformLocation; size: WebGLUniformLocation; flipY: WebGLUniformLocation }>;
	private planarColor: ProgramWithUniforms<{ planeX: WebGLUniformLocation; planeY: WebGLUniformLocation; planeB: WebGLUniformLocation; planeA: WebGLUniformLocation; size: WebGLUniformLocation; flipY: WebGLUniformLocation }>;
	private pack: PlanarProgram;
	private gaborish: ProgramWithUniforms<{ planeX: WebGLUniformLocation; planeY: WebGLUniformLocation; planeB: WebGLUniformLocation; planeA: WebGLUniformLocation; size: WebGLUniformLocation; weight1: WebGLUniformLocation; weight2: WebGLUniformLocation }>;
	private epf1: EpfProgram;
	private epf2: EpfProgram;

	constructor(readonly gl: WebGL2RenderingContext) {
		const framebuffer = gl.createFramebuffer();
		if(!framebuffer) throwError('could not create JXL WebGL framebuffer');
		this.framebuffer = framebuffer;
		const vao = gl.createVertexArray();
		if(!vao) throwError('could not create JXL WebGL vertex array');
		this.vao = vao;
		this.color = makeProgram(gl, COLOR_FRAG_SRC, ['uSource', 'uSize', 'uFlipY'], (u) => ({ source: u.uSource, size: u.uSize, flipY: u.uFlipY }));
		this.planarColor = makeProgram(gl, COLOR_PLANAR_FRAG_SRC, ['uPlaneX', 'uPlaneY', 'uPlaneB', 'uPlaneA', 'uSize', 'uFlipY'], (u) => ({ planeX: u.uPlaneX, planeY: u.uPlaneY, planeB: u.uPlaneB, planeA: u.uPlaneA, size: u.uSize, flipY: u.uFlipY }));
		this.pack = makeProgram(gl, PLANAR_PACK_FRAG_SRC, ['uPlaneX', 'uPlaneY', 'uPlaneB', 'uPlaneA', 'uSize'], (u) => ({ planeX: u.uPlaneX, planeY: u.uPlaneY, planeB: u.uPlaneB, planeA: u.uPlaneA, size: u.uSize }));
		this.gaborish = makeProgram(gl, GABORISH_FRAG_SRC, ['uPlaneX', 'uPlaneY', 'uPlaneB', 'uPlaneA', 'uSize', 'uWeight1', 'uWeight2'], (u) => ({ planeX: u.uPlaneX, planeY: u.uPlaneY, planeB: u.uPlaneB, planeA: u.uPlaneA, size: u.uSize, weight1: u.uWeight1, weight2: u.uWeight2 }));
		this.epf1 = makeProgram(gl, EPF1_FRAG_SRC, ['uSource', 'uSigma', 'uSize', 'uBlockSize'], (u) => ({ source: u.uSource, sigma: u.uSigma, size: u.uSize, blockSize: u.uBlockSize }));
		this.epf2 = makeProgram(gl, EPF2_FRAG_SRC, ['uSource', 'uSigma', 'uSize', 'uBlockSize'], (u) => ({ source: u.uSource, sigma: u.uSigma, size: u.uSize, blockSize: u.uBlockSize }));
	}

	convertToTexture(image: JxlDecodedImage, options: JxlXybRenderOptions = {}): JxlGpuImage {
		this.validateImage(image);
		const gl = this.gl;
		const target = options.target ?? createRgba8Texture(gl);
		configureTexture(gl, target);
		gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, image.width, image.height, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
		this.render(image, options, target);
		return { texture: target, width: image.width, height: image.height, format: 'rgba8' };
	}

	drawToFramebuffer(image: JxlDecodedImage, options: JxlXybRenderOptions = {}): void {
		this.validateImage(image);
		this.render(image, options, null);
	}

	dispose(): void {
		const gl = this.gl;
		gl.deleteFramebuffer(this.framebuffer);
		gl.deleteVertexArray(this.vao);
		gl.deleteProgram(this.color.program);
		gl.deleteProgram(this.planarColor.program);
		gl.deleteProgram(this.pack.program);
		gl.deleteProgram(this.gaborish.program);
		gl.deleteProgram(this.epf1.program);
		gl.deleteProgram(this.epf2.program);
	}

	private validateImage(image: JxlDecodedImage): void {
		if(image.format != 'xyb-f32') throwError('JXL WebGL converter expected xyb-f32 input, got %s', image.format);
		if(image.channels != 4 || image.bitsPerSample != 32) throwError('JXL xyb-f32 metadata mismatch: %d channels at %d bits', image.channels, image.bitsPerSample);
		const expectedBytes = image.width * image.height * 4 * 4;
		if(image.pixels.byteLength != expectedBytes) throwError('JXL xyb-f32 buffer has %d bytes, expected %d', image.pixels.byteLength, expectedBytes);
	}

	private render(image: JxlDecodedImage, options: JxlXybRenderOptions, finalTexture: WebGLTexture | null): void {
		const gl = this.gl;
		const previousFramebuffer = gl.getParameter(gl.FRAMEBUFFER_BINDING) as WebGLFramebuffer | null;
		const previousViewport = gl.getParameter(gl.VIEWPORT) as Int32Array;
		const previousProgram = gl.getParameter(gl.CURRENT_PROGRAM) as WebGLProgram | null;
		const previousVertexArray = gl.getParameter(gl.VERTEX_ARRAY_BINDING) as WebGLVertexArrayObject | null;
		const previousActiveTexture = gl.getParameter(gl.ACTIVE_TEXTURE) as number;
		const blendEnabled = gl.isEnabled(gl.BLEND);
		const ditherEnabled = gl.isEnabled(gl.DITHER);
		const textures: WebGLTexture[] = [];
		const profile = options.onProfile;
		const totalStart = profileStart(profile);
		let stepStart = profileStart(profile);
		const planes = uploadXybaPlanes(gl, image);
		profileStep(profile, 'webgl.upload-xyba-planes', stepStart, image.pixels.byteLength);
		textures.push(planes.x, planes.y, planes.b, planes.a);
		let active: WebGLTexture | null = null;
		const gaborish = resolveGaborish(image, options.applyGaborish);
		const epf = resolveEPF(image, options.applyEPF);
		let passIndex = 0;
		let targetA: WebGLTexture | null = null;
		let targetB: WebGLTexture | null = null;

		try {
			gl.disable(gl.BLEND);
			gl.disable(gl.DITHER);
			gl.bindVertexArray(this.vao);
			if(gaborish || epf) requireFloatRenderTarget(gl);
			const nextTarget = (): WebGLTexture => {
				const useA = passIndex % 2 == 0;
				if(useA) {
					if(!targetA) {
						targetA = createXybaTargetTexture(gl, image.width, image.height);
						textures.push(targetA);
					}
					return targetA;
				}
				if(!targetB) {
					targetB = createXybaTargetTexture(gl, image.width, image.height);
					textures.push(targetB);
				}
				return targetB;
			};

			if(gaborish) {
				const target = nextTarget();
				stepStart = profileStart(profile);
				this.drawGaborish(planes, target, image.width, image.height, gaborish);
				profileStep(profile, 'webgl.submit-gaborish', stepStart);
				active = target;
				passIndex++;
			}

			if(epf) {
				if(!active) {
					const target = nextTarget();
					stepStart = profileStart(profile);
					this.drawPack(planes, target, image.width, image.height);
					profileStep(profile, 'webgl.submit-planar-pack', stepStart);
					active = target;
					passIndex++;
				}
				stepStart = profileStart(profile);
				const sigmaTexture = uploadSigmaTexture(gl, image);
				profileStep(profile, 'webgl.upload-epf-sigma', stepStart, image.restoration.epfSigma.byteLength);
				textures.push(sigmaTexture);
				const target = nextTarget();
				stepStart = profileStart(profile);
				this.drawEPF(this.epf1, active, target, sigmaTexture, image);
				profileStep(profile, 'webgl.submit-epf1', stepStart);
				active = target;
				passIndex++;
				if(image.restoration.epfIters >= 2) {
					const target2 = nextTarget();
					stepStart = profileStart(profile);
					this.drawEPF(this.epf2, active, target2, sigmaTexture, image);
					profileStep(profile, 'webgl.submit-epf2', stepStart);
					active = target2;
					passIndex++;
				}
			}

			stepStart = profileStart(profile);
			if(active) {
				this.drawColor(active, finalTexture, previousFramebuffer, image.width, image.height, options.flipY ?? false);
				profileStep(profile, 'webgl.submit-color-packed', stepStart);
			} else {
				this.drawPlanarColor(planes, finalTexture, previousFramebuffer, image.width, image.height, options.flipY ?? false);
				profileStep(profile, 'webgl.submit-color-planar', stepStart);
			}
		} finally {
			gl.bindFramebuffer(gl.FRAMEBUFFER, this.framebuffer);
			gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, null, 0);
			for(const texture of textures) gl.deleteTexture(texture);
			if(blendEnabled) gl.enable(gl.BLEND); else gl.disable(gl.BLEND);
			if(ditherEnabled) gl.enable(gl.DITHER); else gl.disable(gl.DITHER);
			gl.activeTexture(previousActiveTexture);
			gl.bindVertexArray(previousVertexArray);
			gl.useProgram(previousProgram);
			gl.bindFramebuffer(gl.FRAMEBUFFER, previousFramebuffer);
			gl.viewport(previousViewport[0], previousViewport[1], previousViewport[2], previousViewport[3]);
			profileStep(profile, 'webgl.total', totalStart);
		}
	}

	private drawPack(planes: PlanarTextures, target: WebGLTexture, width: number, height: number): void {
		const gl = this.gl;
		this.bindOutput(target, width, height);
		gl.useProgram(this.pack.program);
		bindPlanes(gl, planes, this.pack.uniforms);
		gl.uniform2i(this.pack.uniforms.size, width, height);
		gl.drawArrays(gl.TRIANGLES, 0, 3);
	}

	private drawGaborish(planes: PlanarTextures, target: WebGLTexture, width: number, height: number, weights: JxlGaborishWeights): void {
		const gl = this.gl;
		this.bindOutput(target, width, height);
		gl.useProgram(this.gaborish.program);
		bindPlanes(gl, planes, this.gaborish.uniforms);
		gl.uniform2i(this.gaborish.uniforms.size, width, height);
		gl.uniform3f(this.gaborish.uniforms.weight1, weights.xWeight1, weights.yWeight1, weights.bWeight1);
		gl.uniform3f(this.gaborish.uniforms.weight2, weights.xWeight2, weights.yWeight2, weights.bWeight2);
		gl.drawArrays(gl.TRIANGLES, 0, 3);
	}

	private drawEPF(program: EpfProgram, source: WebGLTexture, target: WebGLTexture, sigma: WebGLTexture, image: JxlDecodedImage): void {
		const gl = this.gl;
		this.bindOutput(target, image.width, image.height);
		gl.useProgram(program.program);
		bindTexture(gl, 0, source, program.uniforms.source);
		bindTexture(gl, 1, sigma, program.uniforms.sigma);
		gl.uniform2i(program.uniforms.size, image.width, image.height);
		gl.uniform2i(program.uniforms.blockSize, image.restoration.blockColumns, image.restoration.blockRows);
		gl.drawArrays(gl.TRIANGLES, 0, 3);
	}

	private drawColor(source: WebGLTexture, target: WebGLTexture | null, fallbackFramebuffer: WebGLFramebuffer | null, width: number, height: number, flipY: boolean): void {
		const gl = this.gl;
		if(target) this.bindOutput(target, width, height);
		else gl.bindFramebuffer(gl.FRAMEBUFFER, fallbackFramebuffer);
		gl.viewport(0, 0, width, height);
		gl.useProgram(this.color.program);
		bindTexture(gl, 0, source, this.color.uniforms.source);
		gl.uniform2i(this.color.uniforms.size, width, height);
		gl.uniform1i(this.color.uniforms.flipY, flipY ? 1 : 0);
		gl.drawArrays(gl.TRIANGLES, 0, 3);
	}

	private drawPlanarColor(planes: PlanarTextures, target: WebGLTexture | null, fallbackFramebuffer: WebGLFramebuffer | null, width: number, height: number, flipY: boolean): void {
		const gl = this.gl;
		if(target) this.bindOutput(target, width, height);
		else gl.bindFramebuffer(gl.FRAMEBUFFER, fallbackFramebuffer);
		gl.viewport(0, 0, width, height);
		gl.useProgram(this.planarColor.program);
		bindPlanes(gl, planes, this.planarColor.uniforms);
		gl.uniform2i(this.planarColor.uniforms.size, width, height);
		gl.uniform1i(this.planarColor.uniforms.flipY, flipY ? 1 : 0);
		gl.drawArrays(gl.TRIANGLES, 0, 3);
	}

	private bindOutput(target: WebGLTexture, width: number, height: number): void {
		const gl = this.gl;
		gl.bindFramebuffer(gl.FRAMEBUFFER, this.framebuffer);
		gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, target, 0);
		if(gl.checkFramebufferStatus(gl.FRAMEBUFFER) != gl.FRAMEBUFFER_COMPLETE) throwError('JXL WebGL framebuffer is incomplete');
		gl.viewport(0, 0, width, height);
	}
}

function makeProgram<T extends UniformMap>(gl: WebGL2RenderingContext, frag: string, names: string[], map: (uniforms: Record<string, WebGLUniformLocation>) => T): ProgramWithUniforms<T> {
	const program = createProgram(gl, VERT_SRC, frag);
	const uniforms: Record<string, WebGLUniformLocation> = {};
	for(const name of names) uniforms[name] = requiredUniform(gl, program, name);
	return { program, uniforms: map(uniforms) };
}

function resolveGaborish(image: JxlDecodedImage, option: boolean | JxlGaborishWeights | undefined): JxlGaborishWeights | null {
	if(image.restorationApplied || option === undefined || option === false) return null;
	if(option !== true) return option;
	if(!image.restoration.gaborish) return null;
	return image.restoration.gaborishWeights;
}

function resolveEPF(image: JxlDecodedImage, option: boolean | undefined): boolean {
	if(image.restorationApplied || option !== true) return false;
	return image.restoration.epfIters > 0;
}

function requiredUniform(gl: WebGL2RenderingContext, program: WebGLProgram, name: string): WebGLUniformLocation {
	const location = gl.getUniformLocation(program, name);
	if(!location) throwError('JXL WebGL shader missing uniform %s', name);
	return location;
}

function requireFloatRenderTarget(gl: WebGL2RenderingContext): void {
	if(!gl.getExtension('EXT_color_buffer_float')) throwError('JXL WebGL restoration requires EXT_color_buffer_float');
}

function uploadXybaPlanes(gl: WebGL2RenderingContext, image: JxlDecodedImage): PlanarTextures {
	const planeSize = image.width * image.height;
	const samples = new Float32Array(image.pixels);
	return {
		x: uploadPlaneTexture(gl, image.width, image.height, samples.subarray(0, planeSize), 'X'),
		y: uploadPlaneTexture(gl, image.width, image.height, samples.subarray(planeSize, planeSize * 2), 'Y'),
		b: uploadPlaneTexture(gl, image.width, image.height, samples.subarray(planeSize * 2, planeSize * 3), 'B'),
		a: uploadPlaneTexture(gl, image.width, image.height, samples.subarray(planeSize * 3, planeSize * 4), 'alpha'),
	};
}

function uploadPlaneTexture(gl: WebGL2RenderingContext, width: number, height: number, plane: Float32Array, label: string): WebGLTexture {
	const texture = gl.createTexture();
	if(!texture) throwError('could not create JXL %s plane texture', label);
	configureTexture(gl, texture);
	gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
	gl.texImage2D(gl.TEXTURE_2D, 0, gl.R32F, width, height, 0, gl.RED, gl.FLOAT, plane);
	return texture;
}

function bindPlanes(gl: WebGL2RenderingContext, planes: PlanarTextures, uniforms: { planeX: WebGLUniformLocation; planeY: WebGLUniformLocation; planeB: WebGLUniformLocation; planeA: WebGLUniformLocation }): void {
	bindTexture(gl, 0, planes.x, uniforms.planeX);
	bindTexture(gl, 1, planes.y, uniforms.planeY);
	bindTexture(gl, 2, planes.b, uniforms.planeB);
	bindTexture(gl, 3, planes.a, uniforms.planeA);
}

function profileStart(onProfile: ((step: JxlProfileStep) => void) | undefined): number {
	return onProfile ? performance.now() : 0;
}

function profileStep(onProfile: ((step: JxlProfileStep) => void) | undefined, name: string, start: number, bytes?: number): void {
	if(!onProfile) return;
	const step: JxlProfileStep = { name, ms: performance.now() - start };
	if(bytes !== undefined) step.bytes = bytes;
	onProfile(step);
}

function uploadSigmaTexture(gl: WebGL2RenderingContext, image: JxlDecodedImage): WebGLTexture {
	const { blockColumns, blockRows, epfSigma } = image.restoration;
	if(blockColumns <= 0 || blockRows <= 0 || epfSigma.byteLength != blockColumns * blockRows * 4) {
		throwError('JXL EPF sigma metadata mismatch: %d bytes for %dx%d blocks', epfSigma.byteLength, blockColumns, blockRows);
	}
	const texture = gl.createTexture();
	if(!texture) throwError('could not create JXL EPF sigma texture');
	configureTexture(gl, texture);
	gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
	gl.texImage2D(gl.TEXTURE_2D, 0, gl.R32F, blockColumns, blockRows, 0, gl.RED, gl.FLOAT, new Float32Array(epfSigma));
	return texture;
}

function createXybaTargetTexture(gl: WebGL2RenderingContext, width: number, height: number): WebGLTexture {
	const texture = gl.createTexture();
	if(!texture) throwError('could not create JXL XYBA target texture');
	configureTexture(gl, texture);
	gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA32F, width, height, 0, gl.RGBA, gl.FLOAT, null);
	return texture;
}

function createRgba8Texture(gl: WebGL2RenderingContext): WebGLTexture {
	const texture = gl.createTexture();
	if(!texture) throwError('could not create JXL RGBA texture');
	return texture;
}

function configureTexture(gl: WebGL2RenderingContext, texture: WebGLTexture): void {
	gl.bindTexture(gl.TEXTURE_2D, texture);
	gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
	gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
	gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
	gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
}

function bindTexture(gl: WebGL2RenderingContext, unit: number, texture: WebGLTexture, uniform: WebGLUniformLocation): void {
	gl.activeTexture(gl.TEXTURE0 + unit);
	gl.bindTexture(gl.TEXTURE_2D, texture);
	gl.uniform1i(uniform, unit);
}
