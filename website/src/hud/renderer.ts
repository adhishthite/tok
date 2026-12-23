// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import type { HudGeometry, Size } from "./geometry";
import { type Oklch, Palette, toDisplayP3 } from "./palette";

const VERTEX = `#version 300 es
void main() {
  gl_Position = vec4(gl_VertexID == 1 ? 3. : -1., gl_VertexID == 2 ? 3. : -1., 0., 1.);
}`;

// Port of the Metal fragment shader in Sources/HUD/HUDRenderer.swift, without its notch branch.
// Top-origin points, premultiplied alpha. The same distance shades both sides of the glass.
const FRAGMENT = `#version 300 es
precision highp float;
uniform vec4 pill, light;
uniform vec2 screen;
uniform float canvasHeight;
uniform vec3 tint, plateColor, lobes[3];
out vec4 color;

float box(vec2 p, vec2 extent, float r) {
  vec2 q = abs(p) - extent + r;
  return length(max(q, 0.)) + min(max(q.x, q.y), 0.) - r;
}
float gaussian(float d, float sigma) { return exp(-d * d / (2. * sigma * sigma)); }
float over(float a, float b) { return a + b * (1. - a); }
vec4 paint(vec3 rgb, float a) { return vec4(rgb * a, a); }

void main() {
  vec2 pixel = vec2(gl_FragCoord.x, canvasHeight - gl_FragCoord.y);
  vec2 p = pixel / screen.y - vec2(screen.x, 0.);
  vec2 q = p - vec2(0., pill.w);
  vec2 halfSize = pill.xy;
  float e = light.x, aa = .5 / screen.y;
  float d = box(q, halfSize, pill.z);
  float edge = smoothstep(-aa, aa, d), a = 0.;
  float width = 6. + 6. * e, sigma = 11. + 8. * e;
  float spread = 10. + 6. * e;
  float flank = box(q - vec2(0., 8.), halfSize + spread * vec2(1., .4), halfSize.y + .4 * spread);
  a = (.28 + .22 * e) * (8. + 6. * e) * gaussian(flank, 15. + 7. * e) / (2.5066 * (15. + 7. * e));
  a = over(a, (.55 + .30 * e) * (1. - smoothstep(1. - aa, 1. + aa, d)));
  a = over(a, (.30 + .25 * e) * gaussian(max(0., d - width * .25), 1.5));
  a = over(a, (.40 + .25 * e) * width * gaussian(d, sigma) / (2.5066 * sigma));
  a = over(a, (.50 + .25 * e) * width * gaussian(d, sigma * .5) / (1.2533 * sigma));
  vec4 plate = paint(plateColor, light.y);
  plate = mix(plate, vec4(tint, 1.), (.22 + .18 * e) * .32 * gaussian(d, 2.5));
  vec2 orb = q + vec2(halfSize.x - 25., halfSize.y - 16.);
  float level = light.z;
  if (level >= 0. && all(lessThanEqual(abs(orb), vec2(9.)))) {
    vec4 glow = plate;
    for (int i = 0; i < 3; i++) {
      float theta = 6.2831853 * (light.w + float(i) / 3.);
      vec2 center = (2. + 2. * level) * vec2(cos(theta), -sin(theta));
      float lobe = clamp(1. - length(orb - center) / (6. + 2.8 * level), 0., 1.);
      glow = mix(glow, vec4(lobes[i], 1.), .85 * lobe);
    }
    // The page enlarges the overlay, so soften the edge of the 18-point orb tile.
    glow = mix(glow, plate, smoothstep(7., 9., length(orb)));
    float core = over(.95 * (1. - smoothstep(2. - aa, 2. + aa, length(orb))),
                      .4 * gaussian(length(orb), 2.));
    plate = mix(glow, vec4(1.), core);
  }
  // Reach exactly zero at the canvas edge, whatever the energy.
  a *= smoothstep(108., 60., d);
  color = mix(plate, paint(tint, a), edge);
}`;

export interface HudFrame {
  geometry: HudGeometry;
  energy: number;
  plate: number;
  /** Voice level, or -1 to hide the orb. */
  level: number;
  angle: number;
  tint: Oklch;
  lobes: [Oklch, Oklch, Oklch];
}

export class HudRenderer {
  private readonly gl: WebGL2RenderingContext;
  private readonly at: (name: string) => WebGLUniformLocation | null;

  private constructor(
    private readonly canvas: HTMLCanvasElement,
    gl: WebGL2RenderingContext,
    program: WebGLProgram,
  ) {
    this.gl = gl;
    const cache = new Map<string, WebGLUniformLocation | null>();
    this.at = (name) => {
      if (!cache.has(name)) cache.set(name, gl.getUniformLocation(program, name));
      return cache.get(name) ?? null;
    };
  }

  /** Returns null when WebGL2 is unavailable. The caller keeps its plain fallback plate. */
  static create(canvas: HTMLCanvasElement): HudRenderer | null {
    const gl = canvas.getContext("webgl2", { alpha: true, antialias: false, depth: false });
    if (!gl) return null;
    if ("drawingBufferColorSpace" in gl) gl.drawingBufferColorSpace = "display-p3";
    const program = gl.createProgram();
    for (const [type, source] of [
      [gl.VERTEX_SHADER, VERTEX],
      [gl.FRAGMENT_SHADER, FRAGMENT],
    ] as const) {
      const shader = gl.createShader(type);
      if (!shader) return null;
      gl.shaderSource(shader, source);
      gl.compileShader(shader);
      gl.attachShader(program, shader);
    }
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
      if (!gl.isContextLost()) {
        console.warn("Tok overlay shader failed to link", gl.getProgramInfoLog(program));
      }
      return null;
    }
    gl.useProgram(program);
    return new HudRenderer(canvas, gl, program);
  }

  get lost() {
    return this.gl.isContextLost();
  }

  destroy() {
    this.gl.getExtension("WEBGL_lose_context")?.loseContext();
  }

  resize(size: Size, scale: number) {
    const width = Math.round(size.width * scale);
    const height = Math.round(size.height * scale);
    if (this.canvas.width === width && this.canvas.height === height) return;
    this.canvas.width = width;
    this.canvas.height = height;
    this.gl.viewport(0, 0, width, height);
  }

  draw(frame: HudFrame, bounds: Size, scale: number) {
    const { gl, at } = this;
    const { geometry: g } = frame;
    gl.uniform4f(at("pill"), g.width / 2, g.height / 2, g.radius, g.y + g.height / 2);
    gl.uniform2f(at("screen"), bounds.width / 2, scale);
    gl.uniform4f(at("light"), frame.energy, frame.plate, frame.level, frame.angle);
    gl.uniform1f(at("canvasHeight"), this.canvas.height);
    gl.uniform3f(at("tint"), ...toDisplayP3(frame.tint));
    gl.uniform3fv(at("lobes"), frame.lobes.flatMap(toDisplayP3));
    gl.uniform3f(at("plateColor"), ...toDisplayP3(Palette.plate));
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  }
}
