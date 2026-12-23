// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/** Port of `SpringChannel` in Sources/HUD/HUDGeometry.swift. */
export class Spring {
  value: number;
  velocity = 0;
  target: number;
  stiffness: number;
  dampingRatio: number;
  epsilon: number;

  constructor({ value = 0, stiffness = 200, dampingRatio = 1, epsilon = 0.001 } = {}) {
    this.value = value;
    this.target = value;
    this.stiffness = stiffness;
    this.dampingRatio = dampingRatio;
    this.epsilon = epsilon;
  }

  get settled() {
    return (
      Math.abs(this.value - this.target) < this.epsilon &&
      Math.abs(this.velocity) < this.epsilon * 25
    );
  }

  step(dt: number) {
    if (this.settled) return;
    const damping = 2 * Math.sqrt(this.stiffness) * this.dampingRatio;
    const count = Math.max(1, Math.ceil(dt * 120));
    const h = dt / count;
    for (let i = 0; i < count; i++) {
      this.velocity -= (this.stiffness * (this.value - this.target) + damping * this.velocity) * h;
      this.value += this.velocity * h;
    }
    if (this.settled) this.snap();
  }

  snap() {
    this.value = this.target;
    this.velocity = 0;
  }
}
