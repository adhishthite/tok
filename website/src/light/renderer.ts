// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { type Oklch, toDisplayP3 } from "../hud/palette";

/** A capsule of light. Every position and size is in CSS pixels from the top left of the canvas. */
export interface Light {
  x: number;
  y: number;
  width: number;
  height: number;
  color: Oklch;
  /** Opacity of the solid capsule. Zero leaves only its glow. */
  fill: number;
  /** 0 keeps the color, 1 burns the capsule to white like the core of the app icon. */
  heat: number;
  /** Falloff distance and strength of the glow around the capsule. */
  reach: number;
  power: number;
}

/** A rounded pane of glass. It bends whatever light passes behind it. */
export interface Glass {
  x: number;
  y: number;
  width: number;
  height: number;
  radius: number;
  tint: Oklch;
  /** Opacity of the smoke in the glass. */
  smoke: number;
  /** How far the rim displaces the light behind it. */
  bend: number;
  opacity: number;
}

const MAX_LIGHTS = 320;
const MAX_GLASS = 6;
const FLOATS = 12;

const LIGHT_VERTEX = `#version 300 es
layout(location = 0) in vec4 box;
layout(location = 1) in vec4 tone;
layout(location = 2) in vec4 glow;
uniform vec2 size;
out vec2 p;
flat out vec2 extent;
flat out vec4 vTone, vGlow;
void main() {
  vec2 corner = vec2(gl_VertexID & 1, gl_VertexID >> 1) * 2. - 1.;
  extent = box.zw;
  vTone = tone;
  vGlow = glow;
  p = corner * (extent + glow.z * 5. + 1.5);
  vec2 clip = (box.xy + p) / size * 2. - 1.;
  gl_Position = vec4(clip.x, -clip.y, 0., 1.);
}`;

const LIGHT_FRAGMENT = `#version 300 es
precision highp float;
in vec2 p;
flat in vec2 extent;
flat in vec4 vTone, vGlow;
uniform float scale;
out vec4 color;
void main() {
  float r = min(extent.x, extent.y);
  vec2 q = abs(p) - extent + r;
  float d = length(max(q, 0.)) + min(max(q.x, q.y), 0.) - r;
  float aa = .75 / scale;
  float fill = smoothstep(aa, -aa, d) * vGlow.x;
  float t = max(d, 0.) / max(vGlow.z, .001);
  float glow = vGlow.w * (.7 * exp(-t * 1.6) + .3 * exp(-t * .8)) * smoothstep(5., 2.5, t);
  // White at the top, tinted at the foot: the core of the app icon.
  float shade = mix(.02, .3, smoothstep(-extent.y, extent.y, p.y));
  vec3 body = mix(vTone.rgb, mix(vec3(.93, .965, 1.), vTone.rgb, shade), vGlow.y);
  color = vec4(vTone.rgb * glow * (1. - fill) + body * fill, fill + glow * .5 * (1. - fill));
}`;

const SCREEN_VERTEX = `#version 300 es
void main() {
  gl_Position = vec4(gl_VertexID == 1 ? 3. : -1., gl_VertexID == 2 ? 3. : -1., 0., 1.);
}`;

const GLASS_FRAGMENT = `#version 300 es
precision highp float;
uniform sampler2D light;
uniform vec2 size, lamp;
uniform float scale;
uniform int count;
uniform vec4 box[${MAX_GLASS}], tint[${MAX_GLASS}];
uniform vec3 shape[${MAX_GLASS}];
out vec4 color;

float distanceTo(vec2 p, vec2 extent, float r) {
  vec2 q = abs(p) - extent + r;
  return length(max(q, 0.)) + min(max(q.x, q.y), 0.) - r;
}
vec4 behind(vec2 p) { return texture(light, vec2(p.x, size.y - p.y) / size); }

void main() {
  vec2 p = vec2(gl_FragCoord.x, size.y * scale - gl_FragCoord.y) / scale;
  float aa = .75 / scale;
  color = behind(p);
  for (int i = 0; i < count; i++) {
    vec2 q = p - box[i].xy, extent = box[i].zw;
    float r = shape[i].x, bend = shape[i].y, opacity = shape[i].z;
    float d = distanceTo(q, extent, r);
    if (d > 1.5) continue;
    vec2 n = normalize(vec2(
      distanceTo(q + vec2(.5, 0.), extent, r) - distanceTo(q - vec2(.5, 0.), extent, r),
      distanceTo(q + vec2(0., .5), extent, r) - distanceTo(q - vec2(0., .5), extent, r)) + 1e-5);
    // The rim is curved and the middle is flat, so only the rim bends light.
    float bevel = max(8., r * .8);
    float curve = pow(clamp(1. + d / bevel, 0., 1.), 2.5);
    vec2 shift = -n * curve * bend;
    vec4 seen = behind(p + shift);
    seen.r = behind(p + shift * 1.12).r;
    seen.b = behind(p + shift * .88).b;
    float facing = dot(n, normalize(lamp));
    float edge = smoothstep(1.3 + aa, 0., abs(d + .9));
    float rim = edge * (.2 + .8 * pow(max(facing, 0.), 2.) + .4 * pow(max(-facing, 0.), 3.));
    float inner = exp(d / 6.) * (.1 + .16 * max(facing, 0.));
    vec3 pale = mix(tint[i].rgb, vec3(1.), .55);
    float smoke = tint[i].a;
    vec4 pane = vec4(tint[i].rgb * smoke, smoke) + seen * (1. - smoke * .55)
      + vec4(pale, .8) * rim + vec4(tint[i].rgb, .5) * inner;
    color = mix(color, pane, smoothstep(aa, -aa, d) * opacity);
  }
  color = min(color, 1.);
}`;

function compile(gl: WebGL2RenderingContext, vertex: string, fragment: string) {
  const program = gl.createProgram();
  for (const [type, source] of [
    [gl.VERTEX_SHADER, vertex],
    [gl.FRAGMENT_SHADER, fragment],
  ] as const) {
    const shader = gl.createShader(type);
    if (!shader) return null;
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
  }
  gl.linkProgram(program);
  if (gl.getProgramParameter(program, gl.LINK_STATUS)) return program;
  if (!gl.isContextLost()) console.warn("Light shader failed", gl.getProgramInfoLog(program));
  return null;
}

/**
 * Draws capsules of light, then panes of glass that refract them.
 * Scenes add lights and glass each frame and call `draw`. They never touch WebGL.
 */
export class LightRenderer {
  width = 0;
  height = 0;
  /** Direction toward the lamp that catches the glass rims. */
  lamp: [number, number] = [-0.5, -0.86];

  private scale = 1;
  private readonly data = new Float32Array(MAX_LIGHTS * FLOATS);
  private lights = 0;
  private panes: Glass[] = [];
  private readonly texture: WebGLTexture;
  private readonly target: WebGLFramebuffer;
  private readonly uniforms = new Map<string, WebGLUniformLocation | null>();

  private constructor(
    private readonly canvas: HTMLCanvasElement,
    private readonly gl: WebGL2RenderingContext,
    private readonly lightProgram: WebGLProgram,
    private readonly glassProgram: WebGLProgram,
  ) {
    this.texture = gl.createTexture();
    this.target = gl.createFramebuffer();
    gl.bindVertexArray(gl.createVertexArray());
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, this.data.byteLength, gl.DYNAMIC_DRAW);
    for (let i = 0; i < 3; i++) {
      gl.enableVertexAttribArray(i);
      gl.vertexAttribPointer(i, 4, gl.FLOAT, false, FLOATS * 4, i * 16);
      gl.vertexAttribDivisor(i, 1);
    }
    gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
  }

  /** Returns null without WebGL2. The page still works: only the light behind it is missing. */
  static create(canvas: HTMLCanvasElement): LightRenderer | null {
    const gl = canvas.getContext("webgl2", { alpha: true, antialias: false, depth: false });
    if (!gl) return null;
    if ("drawingBufferColorSpace" in gl) gl.drawingBufferColorSpace = "display-p3";
    const lights = compile(gl, LIGHT_VERTEX, LIGHT_FRAGMENT);
    const glass = compile(gl, SCREEN_VERTEX, GLASS_FRAGMENT);
    return lights && glass ? new LightRenderer(canvas, gl, lights, glass) : null;
  }

  destroy() {
    this.gl.getExtension("WEBGL_lose_context")?.loseContext();
  }

  resize(width: number, height: number) {
    const scale = Math.min(devicePixelRatio, 2);
    if (width === this.width && height === this.height && scale === this.scale) return;
    this.width = width;
    this.height = height;
    this.scale = scale;
    this.canvas.width = Math.max(1, Math.round(width * scale));
    this.canvas.height = Math.max(1, Math.round(height * scale));
    const { gl } = this;
    gl.bindTexture(gl.TEXTURE_2D, this.texture);
    gl.texImage2D(
      gl.TEXTURE_2D,
      0,
      gl.RGBA,
      this.canvas.width,
      this.canvas.height,
      0,
      gl.RGBA,
      gl.UNSIGNED_BYTE,
      null,
    );
    for (const name of [gl.TEXTURE_MIN_FILTER, gl.TEXTURE_MAG_FILTER]) {
      gl.texParameteri(gl.TEXTURE_2D, name, gl.LINEAR);
    }
    for (const name of [gl.TEXTURE_WRAP_S, gl.TEXTURE_WRAP_T]) {
      gl.texParameteri(gl.TEXTURE_2D, name, gl.CLAMP_TO_EDGE);
    }
    gl.bindFramebuffer(gl.FRAMEBUFFER, this.target);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.texture, 0);
    gl.viewport(0, 0, this.canvas.width, this.canvas.height);
  }

  light(light: Light) {
    if (this.lights >= MAX_LIGHTS || (light.fill <= 0.002 && light.power <= 0.002)) return;
    const [r, g, b] = toDisplayP3(light.color);
    this.data.set(
      [
        light.x,
        light.y,
        light.width / 2,
        light.height / 2,
        r,
        g,
        b,
        1,
        light.fill,
        light.heat,
        light.reach,
        light.power,
      ],
      this.lights * FLOATS,
    );
    this.lights += 1;
  }

  glass(glass: Glass) {
    if (this.panes.length < MAX_GLASS && glass.opacity > 0.002) this.panes.push(glass);
  }

  draw() {
    const { gl, panes } = this;
    if (this.width > 0 && !gl.isContextLost()) {
      gl.bindFramebuffer(gl.FRAMEBUFFER, panes.length > 0 ? this.target : null);
      gl.clearColor(0, 0, 0, 0);
      gl.clear(gl.COLOR_BUFFER_BIT);
      gl.enable(gl.BLEND);
      gl.useProgram(this.lightProgram);
      this.shared(this.lightProgram);
      gl.bufferSubData(gl.ARRAY_BUFFER, 0, this.data, 0, this.lights * FLOATS);
      gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, this.lights);
      if (panes.length > 0) this.composite();
    }
    this.lights = 0;
    this.panes = [];
  }

  private composite() {
    const { gl, panes } = this;
    const program = this.glassProgram;
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.disable(gl.BLEND);
    gl.useProgram(program);
    this.shared(program);
    gl.bindTexture(gl.TEXTURE_2D, this.texture);
    gl.uniform2f(this.at(program, "lamp"), ...this.lamp);
    gl.uniform1i(this.at(program, "count"), panes.length);
    gl.uniform4fv(
      this.at(program, "box"),
      panes.flatMap(({ x, y, width, height }) => [x, y, width / 2, height / 2]),
    );
    gl.uniform4fv(
      this.at(program, "tint"),
      panes.flatMap(({ tint, smoke }) => [...toDisplayP3(tint), smoke]),
    );
    gl.uniform3fv(
      this.at(program, "shape"),
      panes.flatMap(({ width, height, radius, bend, opacity }) => [
        Math.min(radius, width / 2, height / 2),
        bend,
        opacity,
      ]),
    );
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  }

  private shared(program: WebGLProgram) {
    this.gl.uniform2f(this.at(program, "size"), this.width, this.height);
    this.gl.uniform1f(this.at(program, "scale"), this.scale);
  }

  private at(program: WebGLProgram, name: string) {
    const key = `${program === this.lightProgram ? "light" : "glass"}.${name}`;
    if (!this.uniforms.has(key)) {
      this.uniforms.set(key, this.gl.getUniformLocation(program, name));
    }
    return this.uniforms.get(key) ?? null;
  }
}
