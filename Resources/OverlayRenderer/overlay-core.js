(function (global) {
  'use strict';

  // Three entries since 20 October: the kept default, the owner's pick of
  // the new three (Ember Line and Halo Breath are gone), and Elements, the
  // glow-and-texture pair chosen in the Appearance settings.
  const STYLE_IDS = Object.freeze([
    'liquid_shadow',
    'tide_mark',
    'elements'
  ]);

  const STYLE_CONTRACTS = Object.freeze({
    liquid_shadow: Object.freeze({
      family: 'notch-hero',
      surfacePoints: 29,
      transitionHistorySamples: 8
    }),
    tide_mark: Object.freeze({
      family: 'notch-hero',
      marks: 2,
      transitionHistorySamples: 8
    }),
    elements: Object.freeze({
      family: 'notch-hero',
      layers: 2,
      transitionHistorySamples: 8
    })
  });

  const PREVIEW_ISLAND = Object.freeze({ width: 112, height: 28, corner: 12 });
  const ISLAND = { width: PREVIEW_ISLAND.width, height: PREVIEW_ISLAND.height, corner: PREVIEW_ISLAND.corner };

  const DESIGN = Object.freeze({
    width: 520,
    height: 250,
    stageOverscanBottom: 36,
    stageHeight: 286,
    cropTop: 28,
    historySamples: 8,
    island: PREVIEW_ISLAND
  });

  const MOTION_CONTRACT = Object.freeze({
    // Entry stays quick because the notch has to answer a held key without a
    // wait - that is the reason the curve is front-loaded and it has not
    // changed. It is a little longer than the 180 ms it was, because at 180
    // with an expo-out curve almost all the movement landed in the first two
    // frames and it read as a jump rather than an appearance.
    entryDurationMs: 300,
    // Exit was 140 ms on an expo-IN curve, which barely moves at first and
    // then cuts off - so the overlay hung and then vanished. Nobody is waiting
    // on a disappearance, so it takes its time and eases out instead.
    exitDurationMs: 420,
    reduceMotionEntryDurationMs: 120,
    reduceMotionExitDurationMs: 100,
    quantizedLevels: 16,
    transitionHistorySamples: DESIGN.historySamples,
    shutterAngleDegrees: 360,
    edgeFadeExtent: 0.25,
    edgeTransparentInset: 0.025,
    bottomFadeStart: 0.84,
    bottomTransparentInset: 0.04,
    notchIdleSpread: 1,
    notchMaximumSpread: 6,
    notchIdleDepth: 2,
    notchMaximumDepth: 7,
    notchGlowIdleAlpha: 0.40,
    notchGlowVoiceAlpha: 0.42,
    notchGlowTopFalloff: 0.46,
    notchBreathHz: 1.9,
    notchBreathDepth: 0.10,
    notchSpringOmega: 14,
    notchSpringDamping: 0.62,
    notchSpringCeiling: 1.2,
    meetingFloor: 0.34,
    meetingBreathHz: 0.55,
    meetingBreathDepth: 0.16,
    meetingSummarySeconds: 4.2,
    meetingSummaryFloor: 0.55,
    meetingPulseHz: 0.75,
    meetingPulseFloor: 0.62,
    refineRampSeconds: 3.4,
    refineFloor: 0.22,
    refineShimmerHz: 2.6,
    learningFloor: 0.30,
    learningPulseHz: 0.34,
    learningPulseDepth: 0.34,
    /// How much of a SYNTHETIC pulse reaches stroke WIDTH, as opposed to
    /// light.
    ///
    /// Dictation is the only state whose energy is a real microphone. A voice
    /// falls back to near silence between words, so the outline spends most of
    /// dictation thin and flares only on a word, and that is the look worth
    /// keeping. Every other state runs on an invented pulse with a floor it
    /// never drops below - meetingFloor 0.34, meetingSummaryFloor 0.55,
    /// refineFloor 0.22, learningFloor 0.30 - so riding one with width parks
    /// the outline at its thick end for the whole pass and it reads as a bar
    /// rather than a line. Light still rides the full pulse: the breathing was
    /// never the problem.
    ///
    /// A choice, not a measurement: low enough that a synthetic state sits at
    /// roughly the width dictation shows at rest.
    syntheticWidthDrive: 0.12,
    tunnelLogicalHeight: DESIGN.height,
    stageOverscanBottom: DESIGN.stageOverscanBottom,
    stageHeight: DESIGN.stageHeight
  });

  const ATTACK_TAU = -(1 / 60) / Math.log(1 - 0.22);
  const RELEASE_TAU = -(1 / 60) / Math.log(1 - 0.07);

  // The default style (liquidShadow) strokes its rim at 0.9px. Every style now
  // shares this width so the twelve differ only by colour, never by rim
  // weight - this is a choice the user made, not a measurement, and it is the
  // one number to change or revert to bring back per-style rim thickness.
  const STYLE_STROKE_WIDTH = 0.9;

  function clamp01(value) {
    return Math.max(0, Math.min(1, value));
  }

  function mix(a, b, t) {
    return a + (b - a) * t;
  }

  function expoOut(value) {
    const t = clamp01(value);
    return t === 1 ? 1 : 1 - Math.pow(2, -10 * t);
  }

  function expoIn(value) {
    const t = clamp01(value);
    return t === 0 ? 0 : Math.pow(2, 10 * t - 10);
  }

  function smootherstep(value) {
    const t = clamp01(value);
    return t * t * t * (t * (t * 6 - 15) + 10);
  }

  function edgeOpacity(normalizedX) {
    const distanceToEdge = Math.min(clamp01(normalizedX), clamp01(1 - normalizedX));
    const fadeExtent = MOTION_CONTRACT.edgeFadeExtent;
    const transparentInset = MOTION_CONTRACT.edgeTransparentInset;
    if (distanceToEdge <= transparentInset) return 0;
    if (distanceToEdge >= fadeExtent) return 1;
    return smootherstep((distanceToEdge - transparentInset) / (fadeExtent - transparentInset));
  }

  function bottomOpacity(normalizedY) {
    const y = clamp01(normalizedY);
    const fadeStart = MOTION_CONTRACT.bottomFadeStart;
    const fadeEnd = 1 - MOTION_CONTRACT.bottomTransparentInset;
    if (y <= fadeStart) return 1;
    if (y >= fadeEnd) return 0;
    return 1 - smootherstep((y - fadeStart) / (fadeEnd - fadeStart));
  }

  function quantizeLevel(value) {
    return Math.round(clamp01(value) * 15);
  }

  function quantizedUnit(value) {
    return quantizeLevel(value) / 15;
  }

  function useApertureWidth(apertureWidth, outputWidth) {
    const normalizedOutputWidth = Math.max(1, outputWidth || DESIGN.width);
    const designWidth = (Math.max(1, apertureWidth || PREVIEW_ISLAND.width) / normalizedOutputWidth) * DESIGN.width;
    ISLAND.width = Math.max(40, Math.min(DESIGN.width * 0.82, designWidth));
  }

  function timeConstantAlpha(dt, tau) {
    return 1 - Math.exp(-Math.max(0, dt) / tau);
  }

  function processingEnergy(t) {
    return clamp01(0.30 + Math.sin(t * 2.3) * 0.07 + Math.sin(t * 5.2) * 0.025);
  }

  function demoVoice(t, mode) {
    if (mode === 'processing') return processingEnergy(t);
    const cycle = t % 8.4;
    let target = 0.035;
    if (cycle > 1.0 && cycle < 1.35) target = ((cycle - 1.0) / 0.35) * 0.78;
    else if (cycle >= 1.35 && cycle < 3.0) target = 0.60 + Math.sin(t * 5.4) * 0.18 + Math.sin(t * 10.7) * 0.08;
    else if (cycle >= 3.0 && cycle < 3.45) target = 0.72 - ((cycle - 3.0) / 0.45) * 0.62;
    else if (cycle >= 4.25 && cycle < 4.48) target = ((cycle - 4.25) / 0.23) * 0.98;
    else if (cycle >= 4.48 && cycle < 6.7) target = 0.68 + Math.sin(t * 4.1) * 0.22 + Math.sin(t * 13.2) * 0.07;
    else if (cycle >= 6.7 && cycle < 7.2) target = 0.68 * (1 - (cycle - 6.7) / 0.5);
    return Math.max(0.025, Math.min(1, target));
  }

  /// The refining state is not the microphone: it is a promise that something
  /// better is coming. It starts low, builds without ever falling back, and
  /// shimmers just enough to look alive rather than like a progress bar.
  function refineEnergy(elapsed) {
    const t = clamp01(elapsed / MOTION_CONTRACT.refineRampSeconds);
    const ramp = MOTION_CONTRACT.refineFloor + (1 - MOTION_CONTRACT.refineFloor) * smootherstep(t);
    const shimmer = 0.05 * (1 - t) * Math.sin(elapsed * MOTION_CONTRACT.refineShimmerHz * Math.PI);
    return clamp01(ramp + shimmer);
  }

  /// Crystalline white instead of the grey-to-red body ramp. Cool at rest, pure
  /// white at full energy.
  function whiteFor(e, alpha = 1) {
    const level = clamp01(e);
    const r = Math.round(214 + (255 - 214) * level);
    const g = Math.round(226 + (255 - 226) * level);
    const b = Math.round(245 + (255 - 245) * level);
    return `rgba(${r},${g},${b},${alpha})`;
  }

  /// Meeting recording is a long, quiet state: it holds a low steady level and
  /// breathes slowly, so an hour of it never nags. Nothing here is driven by the
  /// microphone - a meeting notch that flickers with every voice would be
  /// unbearable at that duration.
  function meetingEnergy(elapsed) {
    const depth = MOTION_CONTRACT.meetingBreathDepth;
    const breath = 0.5 + 0.5 * Math.sin(elapsed * MOTION_CONTRACT.meetingBreathHz * Math.PI);
    return clamp01(MOTION_CONTRACT.meetingFloor + depth * breath);
  }

  /// Summarising pulses rather than climbing. A one-way ramp reaches its top and
  /// then looks finished, which is a lie while the model is still working - the
  /// pulse keeps saying "still going" for as long as it takes, and it lives in
  /// the bright half of the range so it reads lighter than recording.
  function meetingSummaryEnergy(elapsed) {
    const entry = smootherstep(clamp01(elapsed / 0.45));
    const swing = 0.5 + 0.5 * Math.sin(elapsed * MOTION_CONTRACT.meetingPulseHz * 2 * Math.PI - Math.PI / 2);
    const floor = MOTION_CONTRACT.meetingPulseFloor;
    return clamp01(floor + (1 - floor) * swing * entry + (1 - entry) * 0.1);
  }

  /// Teaching is the slowest thing the notch ever shows: a pass reads two weeks
  /// of dictation and asks the model about it, which takes tens of seconds and
  /// occasionally minutes. So it pulses slower than everything else and never
  /// reaches full - a bright, fast light for that long would read as an alarm.
  function learningEnergy(elapsed) {
    const entry = smootherstep(clamp01(elapsed / 0.8));
    const swing = 0.5 + 0.5 * Math.sin(elapsed * MOTION_CONTRACT.learningPulseHz * 2 * Math.PI - Math.PI / 2);
    const floor = MOTION_CONTRACT.learningFloor;
    return clamp01(floor + MOTION_CONTRACT.learningPulseDepth * swing * entry);
  }

  /// The teaching colour. Honey gold: warm like the dictation crimson is warm,
  /// but a completely different hue, and nowhere near the violet of a meeting or
  /// the white of a refine. Four states, four colours that survive a glance.
  function amberFor(e, alpha = 1) {
    const level = clamp01(e);
    const from = [206, 152, 60];
    const to = [255, 208, 116];
    const r = Math.round(from[0] + (to[0] - from[0]) * level);
    const g = Math.round(from[1] + (to[1] - from[1]) * level);
    const b = Math.round(from[2] + (to[2] - from[2]) * level);
    return `rgba(${r},${g},${b},${alpha})`;
  }

  /// The meeting colour. Violet at rest, hot magenta-violet at full - far enough
  /// from the crimson of dictation that the two states are never confused.
  function violetFor(e, alpha = 1) {
    const level = clamp01(e);
    // The summary phase sits on a lighter ramp on purpose: same hue, more light,
    // so "working on it" is visibly a brighter state than "recording".
    const bright = activePalette === 'meeting_bright';
    const from = bright ? [188, 150, 255] : [150, 96, 238];
    const to = bright ? [236, 214, 255] : [214, 122, 255];
    const r = Math.round(from[0] + (to[0] - from[0]) * level);
    const g = Math.round(from[1] + (to[1] - from[1]) * level);
    const b = Math.round(from[2] + (to[2] - from[2]) * level);
    return `rgba(${r},${g},${b},${alpha})`;
  }

  /// States that own the notch alone: no waveform, no history, no dimming. The
  /// microphone is either not the subject (refining) or too long-running to
  /// animate (a meeting).
  function isMeetingPalette(palette) {
    return palette === 'meeting' || palette === 'meeting_bright';
  }

  function isNotchOnlyState(stateID) {
    return stateID === 'refining'
      || stateID === 'meeting'
      || stateID === 'meeting_summarizing'
      || stateID === 'learning';
  }

  let activePalette = 'voice';

  function colorFor(e, alpha = 1) {
    if (activePalette === 'refine') return whiteFor(e, alpha);
    // The silent end of the ramp is half way to rose, not grey: at level
    // zero the style used to go grey and the notch read as gone (owner, 20
    // October: "зникає"; captures of build 248 in the pauses between phrases).
    const k = 0.5 + 0.5 * e;
    const r = Math.round(156 + (255 - 156) * k);
    const g = Math.round(161 + (48 - 161) * k);
    const b = Math.round(169 + (68 - 169) * k);
    return `rgba(${r},${g},${b},${alpha})`;
  }

  /// The glow that rides the notch itself. Raspberry rather than the grey-to-red
  /// body ramp, so the hardware cutout reads as lit instead of merely outlined.
  function crimsonFor(e, alpha = 1) {
    // While the full model is thinking, the notch belongs to the same white
    // build-up as the rest of the overlay: one light source, not two.
    if (activePalette === 'refine') return whiteFor(e, alpha);
    if (isMeetingPalette(activePalette)) return violetFor(e, alpha);
    if (activePalette !== 'voice') return amberFor(e, alpha);
    const level = clamp01(e);
    const r = Math.round(168 + (255 - 168) * level);
    const g = Math.round(104 + (42 - 104) * level);
    const b = Math.round(132 + (104 - 132) * level);
    return `rgba(${r},${g},${b},${alpha})`;
  }

  /// A slow sine so a silent notch still breathes. The amplitude collapses as
  /// the voice comes in — breathing must never fight the actual level.
  function breathFactor(time, voice) {
    const depth = MOTION_CONTRACT.notchBreathDepth * (1 - clamp01(voice));
    return 1 - depth + depth * (0.5 + 0.5 * Math.sin((time || 0) * MOTION_CONTRACT.notchBreathHz * Math.PI));
  }

  function notch(ctx, w, energy) {
    const nw = ISLAND.width, nh = ISLAND.height, x = (w - nw) / 2;
    const trace = function () {
      ctx.beginPath();
      ctx.moveTo(x, 0);
      ctx.lineTo(x + nw, 0);
      ctx.lineTo(x + nw, 17);
      ctx.quadraticCurveTo(x + nw, nh, x + nw - 12, nh);
      ctx.lineTo(x + 12, nh);
      ctx.quadraticCurveTo(x, nh, x, 17);
      ctx.closePath();
    };

    const level = typeof energy === 'number' ? clamp01(energy) : 0;
    ctx.save();
    trace();
    ctx.strokeStyle = crimsonFor(level, 0.10 + level * 0.34);
    ctx.lineWidth = 1.6 + level * 2.4;
    ctx.shadowColor = crimsonFor(level, 0.32 + level * 0.42);
    ctx.shadowBlur = 8 + level * 20;
    ctx.stroke();
    ctx.restore();

    ctx.fillStyle = '#000';
    trace();
    ctx.fill();
  }

  function mod(value, divisor) {
    return ((value % divisor) + divisor) % divisor;
  }

  function previewPresence(t) {
    return 1;
  }

  function drawHeroNotchBody(ctx, w, e, presence) {
    drawNativeNotchBody(ctx, w, ISLAND.width, ISLAND.height, e, presence);
  }

  function drawLiquidShadow(s, t, e) {
    const {ctx, w} = s;
    const depth = 8 + e * 18;
    ctx.save();
    ctx.beginPath();
    ctx.moveTo(w / 2 - ISLAND.width / 2, ISLAND.height - 2);
    for (let point = 0; point <= 28; point++) {
      const x = w / 2 - ISLAND.width / 2 + point * ISLAND.width / 28;
      const centerWeight = 1 - Math.abs(point - 14) / 14;
      const y = ISLAND.height + centerWeight * depth + Math.sin(point * 0.8 + t * 4) * e * 3;
      ctx.lineTo(x, y);
    }
    ctx.strokeStyle = colorFor(e, 0.78);
    ctx.lineWidth = STYLE_STROKE_WIDTH;
    ctx.shadowColor = colorFor(e, 0.48);
    ctx.shadowBlur = 10 + e * 5;
    ctx.stroke();
    ctx.restore();

    for (let drop = 0; drop < 3; drop++) {
      const x = w / 2 + (drop - 1) * 22 + Math.sin(t * 2 + drop) * 5;
      const y = 58 + drop * 20 + (Math.sin(t * 2.7 + drop) + 1) * e * 16;
      ctx.fillStyle = colorFor(e, 0.30 + drop * 0.08);
      ctx.beginPath();
      ctx.arc(x, y, 1.4 + e * 1.7, 0, Math.PI * 2);
      ctx.fill();
    }
  }

  // The three styles added on 20 October, on the owner's ask for new ones
  // that fit the notch: red, minimal, one idea each. They share the hero
  // notch body, colorFor and STYLE_STROKE_WIDTH with Liquid Shadow and draw
  // only below the island, never over it.

  // Tide: a soft glowing bar under the island that grows with the voice,
  // and a fainter one below it where the tide last reached. Fills with a
  // long shadow, so it reads as light on glass rather than a line.
  function tideBar(ctx, w, e, halfWidth, top, thickness, alpha, blur) {
    const grad = ctx.createLinearGradient(w / 2 - halfWidth, 0, w / 2 + halfWidth, 0);
    grad.addColorStop(0, colorFor(e, 0));
    grad.addColorStop(0.5, colorFor(e, alpha));
    grad.addColorStop(1, colorFor(e, 0));
    ctx.save();
    ctx.globalCompositeOperation = 'destination-over';
    ctx.fillStyle = grad;
    ctx.shadowColor = colorFor(e, alpha);
    ctx.shadowBlur = blur;
    ctx.beginPath();
    ctx.ellipse(w / 2, top, halfWidth, thickness, 0, 0, Math.PI * 2);
    ctx.fill();
    ctx.restore();
  }

  function drawTideMark(s, t, e) {
    const {ctx, w} = s;
    const half = 14 + e * (ISLAND.width / 2 + 90);
    const y = ISLAND.height + 10 + Math.sin(t * 1.9) * 0.8;
    tideBar(ctx, w, e, half, y, 2.2 + e * 2.4, 0.45 + e * 0.5, 14 + e * 12);
    tideBar(ctx, w, e, half * 0.7, y + 9, 1.2 + e * 1.2, 0.16 + e * 0.22, 8);
    ctx.save();
    ctx.globalCompositeOperation = 'destination-over';
    ctx.beginPath();
    ctx.moveTo(w / 2 - half, y);
    ctx.lineTo(w / 2 + half, y);
    ctx.strokeStyle = colorFor(e, 0.35 + e * 0.5);
    ctx.lineWidth = STYLE_STROKE_WIDTH;
    ctx.stroke();
    ctx.restore();
  }

  // 20 October, the owner: "розділи текстуру і глоу частини як різні
  // елементи взагалі". A style is two independent layers from here: a glow
  // (soft light behind the body, 'destination-over', blur allowed) and a
  // texture (crisp detail in front, one stroke width, no blur of its own).
  // Each has its own variants; the runtime and the snapshot take them by id
  // next to styleID. Liquid Shadow and Tide Mark keep their own drawers.
  //
  // Placement: the stage is drawn in design units and later squeezed onto
  // the strip under the notch (x by stage.sx, y by stage.sy), and the body
  // itself hangs `depth` output pixels below the aperture, more with the
  // voice. The hero bloom covers roughly the first 16 output pixels under
  // the body, in the same hue, so a crisp element placed there is lost in
  // it (measured 20 October: ticks and dots at +5 px were invisible).
  // Elements are placed from the seam, in output pixels, below that bloom.
  const GLOW_IDS = Object.freeze(['none', 'seam', 'wash', 'corners', 'beam']);
  const TEXTURE_IDS = Object.freeze(['none', 'wave', 'drops', 'ticks', 'grain']);

  function elementsFor(source) {
    const glowID = source && GLOW_IDS.includes(source.glowID) ? source.glowID : null;
    const textureID = source && TEXTURE_IDS.includes(source.textureID) ? source.textureID : null;
    if (glowID === null && textureID === null) return null;
    return {glowID: glowID || 'none', textureID: textureID || 'none'};
  }

  /// Tells the stage how it will be shown: the scale of its units in output
  /// pixels, and the body's current drive (the spring, or the energy when
  /// there is no spring). `null` sizes mean the stage is shown as drawn.
  function useOutputGeometry(stage, outputWidth, outputHeight, apertureHeight, drive) {
    const squeezed = outputWidth && outputHeight && apertureHeight > 0;
    stage.sx = squeezed ? outputWidth / DESIGN.width : 1;
    stage.sy = squeezed ? (outputHeight - apertureHeight) / (DESIGN.stageHeight - DESIGN.cropTop) : 1;
    stage.drive = clamp01(typeof drive === 'number' ? drive : 0);
  }

  function stageX(stage, outputPixels) {
    return outputPixels / (stage.sx || 1);
  }

  function stageY(stage, outputPixels) {
    return outputPixels / (stage.sy || 1);
  }

  /// The body's lower edge in stage units, for the current drive.
  function seamY(stage) {
    const depth = mix(MOTION_CONTRACT.notchIdleDepth, MOTION_CONTRACT.notchMaximumDepth, stage.drive || 0);
    return ISLAND.height + stageY(stage, depth);
  }

  // Seam: Tide Mark's two bars of light, the owner's pick, hugging the
  // body's lower edge wherever it is.
  function glowSeam(s, t, e) {
    const {ctx, w} = s;
    const half = 14 + e * (ISLAND.width / 2 + 90);
    const y = seamY(s) + stageY(s, 5) + Math.sin(t * 1.9) * 0.8;
    tideBar(ctx, w, e, half, y, 2.2 + e * 2.4, 0.45 + e * 0.5, 14 + e * 12);
    tideBar(ctx, w, e, half * 0.7, y + stageY(s, 7), 1.2 + e * 1.2, 0.16 + e * 0.22, 8);
  }

  // Wash: light leaking from under the body onto the bar. Wide, flat and
  // short, fading in every direction, no edge anywhere; reaches past the
  // hero bloom to the sides and below it.
  function glowWash(s, t, e) {
    const {ctx, w} = s;
    const cx = w / 2;
    const top = seamY(s) - 1;
    const halfW = ISLAND.width / 2 + stageX(s, 40 + e * 220);
    const depth = stageY(s, 16 + e * 30 + Math.sin(t * 1.9) * 1.5);
    const peak = 0.34 + e * 0.5;
    ctx.save();
    ctx.globalCompositeOperation = 'destination-over';
    ctx.beginPath();
    ctx.rect(0, top, w, depth + 2);
    ctx.clip();
    ctx.translate(cx, top);
    ctx.scale(1, depth / halfW);
    const grad = ctx.createRadialGradient(0, 0, 0, 0, 0, halfW);
    grad.addColorStop(0, colorFor(e, peak));
    grad.addColorStop(0.5, colorFor(e, peak * 0.4));
    grad.addColorStop(1, colorFor(e, 0));
    ctx.fillStyle = grad;
    ctx.beginPath();
    ctx.arc(0, 0, halfW, 0, Math.PI * 2);
    ctx.fill();
    ctx.restore();
  }

  // Corners: two pools of light under the body's corners, breathing,
  // reaching outward as the voice rises.
  function glowCorners(s, t, e) {
    const {ctx, w} = s;
    const breath = 0.5 + 0.5 * Math.sin(t * 1.9);
    const offset = ISLAND.width / 2 - 2 + stageX(s, e * 10);
    const rx = stageX(s, 18 + e * 30 + breath * 2);
    const ry = stageY(s, 7 + e * 9);
    const y = seamY(s) + stageY(s, 3);
    const peak = 0.5 + e * 0.5;
    for (const side of [-1, 1]) {
      const x = w / 2 + side * offset;
      ctx.save();
      ctx.globalCompositeOperation = 'destination-over';
      ctx.translate(x, y);
      ctx.scale(rx, ry);
      const grad = ctx.createRadialGradient(0, 0, 0, 0, 0, 1);
      grad.addColorStop(0, colorFor(e, peak));
      grad.addColorStop(0.45, colorFor(e, peak * 0.35));
      grad.addColorStop(1, colorFor(e, 0));
      ctx.fillStyle = grad;
      ctx.beginPath();
      ctx.arc(0, 0, 1, 0, Math.PI * 2);
      ctx.fill();
      ctx.restore();
    }
  }

  // Beam: a soft beam pointing down from the body's centre, narrow at the
  // seam, wider and fainter as it falls, longer with the voice.
  function glowBeam(s, t, e) {
    const {ctx, w} = s;
    const cx = w / 2;
    const top = seamY(s) - 1;
    const length = stageY(s, 18 + e * 64 + Math.sin(t * 1.9) * 2);
    const topHalf = stageX(s, 5 + e * 3);
    const bottomHalf = stageX(s, 9 + e * 16);
    const grad = ctx.createLinearGradient(0, top, 0, top + length);
    grad.addColorStop(0, colorFor(e, 0.5 + e * 0.4));
    grad.addColorStop(1, colorFor(e, 0));
    ctx.save();
    ctx.globalCompositeOperation = 'destination-over';
    ctx.fillStyle = grad;
    ctx.shadowColor = colorFor(e, 0.5);
    ctx.shadowBlur = 8 + e * 8;
    ctx.beginPath();
    ctx.moveTo(cx - topHalf, top);
    ctx.lineTo(cx + topHalf, top);
    ctx.lineTo(cx + bottomHalf, top + length);
    ctx.lineTo(cx - bottomHalf, top + length);
    ctx.closePath();
    ctx.fill();
    ctx.restore();
  }

  // Wave: Liquid Shadow's wave as a crisp line, no light of its own.
  function textureWave(s, t, e) {
    const {ctx, w} = s;
    const depth = 8 + e * 18;
    ctx.save();
    ctx.beginPath();
    ctx.moveTo(w / 2 - ISLAND.width / 2, ISLAND.height - 2);
    for (let point = 0; point <= 28; point++) {
      const x = w / 2 - ISLAND.width / 2 + point * ISLAND.width / 28;
      const centerWeight = 1 - Math.abs(point - 14) / 14;
      const y = ISLAND.height + centerWeight * depth + Math.sin(point * 0.8 + t * 4) * e * 3;
      ctx.lineTo(x, y);
    }
    ctx.strokeStyle = colorFor(e, 0.78);
    ctx.lineWidth = STYLE_STROKE_WIDTH;
    ctx.stroke();
    ctx.restore();
  }

  // Drops: Liquid Shadow's three drops.
  function textureDrops(s, t, e) {
    const {ctx, w} = s;
    for (let drop = 0; drop < 3; drop++) {
      const x = w / 2 + (drop - 1) * 22 + Math.sin(t * 2 + drop) * 5;
      const y = 58 + drop * 20 + (Math.sin(t * 2.7 + drop) + 1) * e * 16;
      ctx.fillStyle = colorFor(e, 0.30 + drop * 0.08);
      ctx.beginPath();
      ctx.arc(x, y, 1.4 + e * 1.7, 0, Math.PI * 2);
      ctx.fill();
    }
  }

  // Ticks: a row of thin ticks under the bloom, a level meter the width of
  // the notch. Each tick rises with the voice and dances to its own phase.
  function textureTicks(s, t, e) {
    const {ctx, w} = s;
    const count = 17;
    const pitch = stageX(s, 6);
    const top = seamY(s) + stageY(s, 12);
    const middle = (count - 1) / 2;
    ctx.save();
    ctx.lineWidth = STYLE_STROKE_WIDTH;
    for (let i = 0; i < count; i++) {
      const x = w / 2 + (i - middle) * pitch;
      const centerWeight = 1 - Math.abs(i - middle) / middle;
      const dance = 0.5 + 0.5 * Math.sin(t * 6 + i * 0.9);
      const height = stageY(s, 2 + e * (3 + 12 * dance) * (0.4 + 0.6 * centerWeight));
      ctx.strokeStyle = colorFor(e, (0.35 + e * 0.6) * (0.5 + 0.5 * centerWeight));
      ctx.beginPath();
      ctx.moveTo(x, top);
      ctx.lineTo(x, top + height);
      ctx.stroke();
    }
    ctx.restore();
  }

  // Grain: fixed specks in a band under the bloom, each twinkling on its
  // own clock; the band widens and brightens with the voice. Positions come
  // from a small deterministic generator, so a frame is reproducible. The
  // specks are filled in six alpha groups, not one fill each: 140 fills
  // with their own style cost 3.4 ms a frame, six cost well under one.
  function textureGrain(s, t, e) {
    const {ctx, w} = s;
    const cx = w / 2;
    const halfW = stageX(s, 44 + e * 120);
    const top = seamY(s) + stageY(s, 8);
    const depth = stageY(s, 8 + e * 24);
    let seed = 7;
    const next = function () {
      seed = (seed * 1103515245 + 12345) % 2147483648;
      return seed / 2147483648;
    };
    const groups = [[], [], [], [], [], []];
    const peak = 0.18 + e * 0.62;
    for (let i = 0; i < 140; i++) {
      const u = next() * 2 - 1;
      const v = next();
      const jitter = next();
      const twinkle = 0.5 + 0.5 * Math.sin(t * 3 + i * 1.7);
      const x = cx + u * halfW * (0.6 + 0.4 * jitter);
      const y = top + v * v * depth;
      const falloff = (1 - Math.abs(u)) * (1 - v * 0.6);
      const alpha = peak * falloff * (0.4 + 0.6 * twinkle);
      const group = Math.min(5, Math.floor(alpha / peak * 6));
      groups[group].push(x, y);
    }
    ctx.save();
    for (let g = 0; g < groups.length; g++) {
      const points = groups[g];
      if (!points.length) continue;
      ctx.fillStyle = colorFor(e, peak * (g + 0.5) / 6);
      ctx.beginPath();
      for (let k = 0; k < points.length; k += 2) {
        ctx.rect(Math.round(points[k]), Math.round(points[k + 1]), 1, 1);
      }
      ctx.fill();
    }
    ctx.restore();
  }

  function drawGlowElement(s, glowID, t, e) {
    switch (glowID) {
      case 'seam': glowSeam(s, t, e); break;
      case 'wash': glowWash(s, t, e); break;
      case 'corners': glowCorners(s, t, e); break;
      case 'beam': glowBeam(s, t, e); break;
      default: break;
    }
  }

  function drawTextureElement(s, textureID, t, e) {
    switch (textureID) {
      case 'wave': textureWave(s, t, e); break;
      case 'drops': textureDrops(s, t, e); break;
      case 'ticks': textureTicks(s, t, e); break;
      case 'grain': textureGrain(s, t, e); break;
      default: break;
    }
  }

  function renderStyle(stageState, styleID, t, e, presence, includeHeroBody = true, elements = null) {
    stageState.ctx.globalAlpha = 1;
    if (includeHeroBody && presence > 0) {
      drawHeroNotchBody(stageState.ctx, stageState.w, e, presence);
    }
    if (elements) {
      drawTextureElement(stageState, elements.textureID, t, e);
      drawGlowElement(stageState, elements.glowID, t, e);
      return;
    }
    switch (styleID) {
      case 'elements':
        // Elements without a chosen pair (the preview page, an old state):
        // the owner's pick, the seam and no texture.
        drawGlowElement(stageState, 'seam', t, e);
        break;
      case 'tide_mark':
        drawTideMark(stageState, t, e);
        break;
      case 'liquid_shadow':
      default:
        drawLiquidShadow(stageState, t, e);
        break;
    }
  }

  function createCanvas(width, height) {
    const canvas = global.document.createElement('canvas');
    canvas.width = width;
    canvas.height = height;
    return canvas;
  }

  function createStageState() {
    const canvas = createCanvas(DESIGN.width, DESIGN.stageHeight);
    const ctx = canvas.getContext('2d', { alpha: true });
    return { canvas, ctx, w: DESIGN.width, h: DESIGN.height, history: [] };
  }

  function copyCanvas(source) {
    const clone = createCanvas(source.width, source.height);
    clone.getContext('2d', { alpha: true }).drawImage(source, 0, 0);
    return clone;
  }

  // The two mask gradients depend on the size only; built once per size
  // instead of 66 colour stops per frame.
  let viewportMaskCache = null;

  function viewportMaskGradients(ctx, width, height) {
    if (viewportMaskCache && viewportMaskCache.width === width && viewportMaskCache.height === height) {
      return viewportMaskCache;
    }
    const stops = 32;
    const horizontal = ctx.createLinearGradient(0, 0, width, 0);
    const vertical = ctx.createLinearGradient(0, 0, 0, height);
    for (let index = 0; index <= stops; index++) {
      const t = index / stops;
      horizontal.addColorStop(t, `rgba(255,255,255,${edgeOpacity(t)})`);
      vertical.addColorStop(t, `rgba(255,255,255,${bottomOpacity(t)})`);
    }
    viewportMaskCache = {width, height, horizontal, vertical};
    return viewportMaskCache;
  }

  function applyViewportMask(ctx, width, height) {
    const gradients = viewportMaskGradients(ctx, width, height);
    ctx.save();
    ctx.globalCompositeOperation = 'destination-in';
    ctx.fillStyle = gradients.horizontal;
    ctx.fillRect(0, 0, width, height);
    ctx.fillStyle = gradients.vertical;
    ctx.fillRect(0, 0, width, height);
    ctx.restore();
  }

  function drawStageFrame(destinationCtx, stageCanvas, width, height, includeNotch, styleID, presence, apertureWidth) {
    if (includeNotch) {
      destinationCtx.drawImage(stageCanvas, 0, 0, stageCanvas.width, stageCanvas.height, 0, 0, width, height);
      return;
    }

    const drawCroppedStage = function () {
      destinationCtx.drawImage(
        stageCanvas,
        0,
        DESIGN.cropTop,
        stageCanvas.width,
        stageCanvas.height - DESIGN.cropTop,
        0,
        0,
        width,
        height
      );
    };

    const clampedPresence = clamp01(presence);
    const collapsedScale = Math.max(0.01, Math.min(1, apertureWidth / Math.max(1, width)));
    const horizontalScale = collapsedScale + clampedPresence * (1 - collapsedScale);
    const verticalScale = 0.025 + clampedPresence * 0.975;
    const pivotY = ((ISLAND.height - 0.35 - DESIGN.cropTop) / (stageCanvas.height - DESIGN.cropTop)) * height;

    destinationCtx.save();
    destinationCtx.beginPath();
    destinationCtx.rect(0, 0, width, height);
    destinationCtx.clip();
    destinationCtx.globalAlpha *= Math.min(1, clampedPresence * 4);
    destinationCtx.translate(width / 2, pivotY);
    destinationCtx.scale(horizontalScale, verticalScale);
    destinationCtx.translate(-width / 2, -pivotY);
    drawCroppedStage();
    destinationCtx.restore();
  }

  function blitStage(destinationCtx, stageCanvas, width, height, includeNotch, styleID, presence, apertureWidth) {
    drawStageFrame(destinationCtx, stageCanvas, width, height, includeNotch, styleID, presence, apertureWidth);
    applyViewportMask(destinationCtx, width, height);
  }

  /// The trail behind a fast entry or exit: the last `historySamples` stage
  /// frames. The canvases are allocated once and reused for the life of the
  /// renderer. A fresh canvas per frame (sixty allocations a second of
  /// stage-sized backing store) and a fresh set per dictation both left
  /// WebKit's canvas budget to the collector, and when it ran out, every
  /// later canvas fell back to the CPU: measured 20 October, the same frame
  /// cost 0.03 ms on the first dictations of a session and 1.5-3 ms after.
  class HistoryRing {
    constructor(sampleCount) {
      this.pool = [];
      for (let index = 0; index < sampleCount; index++) {
        this.pool.push(createCanvas(DESIGN.width, DESIGN.stageHeight));
      }
      this.frames = [];
    }

    get length() {
      return this.frames.length;
    }

    reset() {
      this.frames = [];
    }

    push(stageCanvas, styleID, presence, apertureWidth, energy) {
      const canvas = this.frames.length >= this.pool.length
        ? this.frames.pop().canvas
        : this.pool[this.frames.length];
      const ctx = canvas.getContext('2d', { alpha: true });
      ctx.clearRect(0, 0, canvas.width, canvas.height);
      ctx.drawImage(stageCanvas, 0, 0);
      this.frames.unshift({
        canvas: canvas,
        styleID: styleID,
        presence: presence,
        apertureWidth: apertureWidth,
        energy: energy
      });
    }
  }

  function pushHistoryFrame(history, stageCanvas, styleID, presence, apertureWidth, energy) {
    if (history instanceof HistoryRing) {
      history.push(stageCanvas, styleID, presence, apertureWidth, energy);
      return;
    }
    // Preview cards keep the plain array.
    history.unshift({
      canvas: copyCanvas(stageCanvas),
      styleID: styleID,
      presence: presence,
      apertureWidth: apertureWidth,
      energy: energy
    });
    if (history.length > DESIGN.historySamples) history.pop();
  }

  function historyFramesOf(history) {
    return history instanceof HistoryRing ? history.frames : history;
  }

  function transitionMagnitude(previous, current) {
    if (!previous) return 0;
    // Temporal blur belongs to the fast notch entry/exit only. Applying it to
    // every microphone-level update stacks red silhouettes and costs frames.
    return Math.abs(previous.presence - current.presence);
  }

  function drawHistoryFrames(destinationCtx, history, width, height, includeNotch, magnitude) {
    const historyFrames = historyFramesOf(history);
    if (!historyFrames.length || magnitude < 0.002) return;
    for (let index = historyFrames.length - 1; index >= 0; index--) {
      const alpha = Math.min(0.22, magnitude * 2.4) * Math.exp(-index * 0.46);
      if (alpha < 0.006) continue;
      const frame = historyFrames[index];
      destinationCtx.save();
      destinationCtx.globalAlpha = alpha;
      drawStageFrame(
        destinationCtx,
        frame.canvas,
        width,
        height,
        includeNotch,
        frame.styleID,
        frame.presence,
        frame.apertureWidth
      );
      destinationCtx.restore();
    }
  }

  function drawMessage(messageNode, message) {
    if (!messageNode) return;
    messageNode.textContent = message || '';
    messageNode.style.opacity = message ? '1' : '0';
  }

  function nativeNotchGeometry(width, apertureWidth, apertureHeight, energy, presence, swell) {
    const voice = expoOut(energy) * presence;
    // The spring value drives geometry only. Colour still follows the measured
    // level, so an overshoot widens the notch without also reddening it.
    const drive = (typeof swell === 'number'
      ? Math.max(0, Math.min(MOTION_CONTRACT.notchSpringCeiling, swell))
      : expoOut(energy)) * presence;
    const reveal = expoOut(presence);
    const centerX = width / 2;
    const notchHalf = apertureWidth / 2;
    const spread = mix(MOTION_CONTRACT.notchIdleSpread, MOTION_CONTRACT.notchMaximumSpread, drive) * reveal;
    const depth = mix(MOTION_CONTRACT.notchIdleDepth, MOTION_CONTRACT.notchMaximumDepth, drive) * reveal;
    const bottom = apertureHeight + depth;
    const shoulderRadius = 0;
    const radius = (12 + drive * 3) * reveal;
    const left = centerX - notchHalf - spread;
    const right = centerX + notchHalf + spread;
    const outerLeft = left - shoulderRadius;
    const outerRight = right + shoulderRadius;
    return {
      left,
      right,
      outerLeft,
      outerRight,
      bottom,
      radius,
      shoulderRadius,
      spread,
      depth,
      voice,
      drive,
      reveal
    };
  }

  function traceNativeNotchBody(ctx, geometry) {
    const {left, right, outerLeft, outerRight, bottom, radius, shoulderRadius} = geometry;
    ctx.beginPath();
    ctx.moveTo(outerLeft, 0);
    ctx.quadraticCurveTo(left, 0, left, shoulderRadius);
    ctx.lineTo(left, bottom - radius);
    ctx.quadraticCurveTo(left, bottom, left + radius, bottom);
    ctx.lineTo(right - radius, bottom);
    ctx.quadraticCurveTo(right, bottom, right, bottom - radius);
    ctx.lineTo(right, shoulderRadius);
    ctx.quadraticCurveTo(right, 0, outerRight, 0);
    ctx.closePath();
  }

  /// The lit contour of the notch: both flanks from the screen edge down plus
  /// the bottom curve. Open at the top because that side is the screen edge.
  function traceNotchOutline(ctx, geometry) {
    const {left, right, bottom, radius} = geometry;
    ctx.beginPath();
    ctx.moveTo(left, 0);
    ctx.lineTo(left, bottom - radius);
    ctx.quadraticCurveTo(left, bottom, left + radius, bottom);
    ctx.lineTo(right - radius, bottom);
    ctx.quadraticCurveTo(right, bottom, right, bottom - radius);
    ctx.lineTo(right, 0);
  }

  /// Light spilling outwards, drawn before the black body so the notch sits in
  /// the glow instead of on top of it. This is what makes the cutout itself
  /// look lit from every side rather than underlined at the bottom.
  function drawActivationHalo(ctx, geometry, energy, presence, breath, gain = 1) {
    const {voice, drive} = geometry;
    const swell = typeof drive === 'number' ? drive : voice;
    const alpha = Math.min(0.95,
      (MOTION_CONTRACT.notchGlowIdleAlpha + swell * MOTION_CONTRACT.notchGlowVoiceAlpha)
        * presence
        * breath
        * gain);
    if (alpha < 0.004) return;

    ctx.save();
    traceNotchOutline(ctx, geometry);
    ctx.strokeStyle = crimsonFor(energy, alpha);
    // Width follows a damped drive while teaching; alpha and blur above still
    // follow the full swell. See MOTION_CONTRACT.syntheticWidthDrive.
    const widthSwell = activePalette !== 'voice'
      ? swell * MOTION_CONTRACT.syntheticWidthDrive
      : swell;
    ctx.lineWidth = (2.2 + widthSwell * 3.4) * gain;
    ctx.lineCap = 'round';
    ctx.shadowColor = crimsonFor(energy, Math.min(0.9, alpha * 1.9));
    ctx.shadowBlur = (12 + swell * 26) * gain;
    ctx.stroke();
    // Second pass with no stroke alpha of its own: the blur alone widens the
    // spill so the light reaches past the shoulders.
    ctx.strokeStyle = crimsonFor(energy, alpha * 0.45);
    ctx.lineWidth = 0.9 * gain;
    ctx.shadowBlur = (24 + swell * 38) * gain;
    ctx.stroke();

    // The crisp contour, brightest at the bottom and fading towards the screen
    // edge so the flanks read as one light source rather than two extra lines.
    // Stroked before the body fill on purpose: the inner half is covered, which
    // keeps the black cutout pure black — the app's own invariant.
    const edgeAlpha = (0.40 + geometry.voice * 0.45) * presence * breath;
    const contour = ctx.createLinearGradient(0, 0, 0, Math.max(1, geometry.bottom));
    contour.addColorStop(0, crimsonFor(energy, edgeAlpha * MOTION_CONTRACT.notchGlowTopFalloff * 0.5));
    contour.addColorStop(0.55, crimsonFor(energy, edgeAlpha * MOTION_CONTRACT.notchGlowTopFalloff));
    contour.addColorStop(1, crimsonFor(energy, edgeAlpha));

    traceNotchOutline(ctx, geometry);
    ctx.strokeStyle = contour;
    const widthVoice = activePalette !== 'voice'
      ? geometry.voice * MOTION_CONTRACT.syntheticWidthDrive
      : geometry.voice;
    ctx.lineWidth = 1.4 + widthVoice * 1.8;
    ctx.shadowColor = crimsonFor(energy, edgeAlpha * 0.8);
    ctx.shadowBlur = 4 + geometry.voice * 12;
    ctx.stroke();
    ctx.restore();
  }

  function drawActivationEdge(ctx, geometry, energy, presence, breath) {
    const {left, right, bottom, radius, voice} = geometry;
    const edgeAlpha = (0.40 + voice * 0.45) * presence * (typeof breath === 'number' ? breath : 1);

    // The bright core of the bottom curve, kept as a separate pass so the lit
    // contour never loses its centre accent.
    const edgeGradient = ctx.createLinearGradient(left, bottom, right, bottom);
    edgeGradient.addColorStop(0, crimsonFor(energy, 0));
    edgeGradient.addColorStop(0.16, crimsonFor(energy, edgeAlpha * 0.26));
    edgeGradient.addColorStop(0.38, crimsonFor(energy, edgeAlpha * 0.78));
    edgeGradient.addColorStop(0.5, crimsonFor(energy, edgeAlpha));
    edgeGradient.addColorStop(0.62, crimsonFor(energy, edgeAlpha * 0.78));
    edgeGradient.addColorStop(0.84, crimsonFor(energy, edgeAlpha * 0.26));
    edgeGradient.addColorStop(1, crimsonFor(energy, 0));

    ctx.beginPath();
    ctx.moveTo(left, bottom - radius * 0.54);
    ctx.quadraticCurveTo(left, bottom, left + radius, bottom);
    ctx.lineTo(right - radius, bottom);
    ctx.quadraticCurveTo(right, bottom, right, bottom - radius * 0.54);
    ctx.strokeStyle = edgeGradient;
    const edgeWidthVoice = activePalette !== 'voice'
      ? voice * MOTION_CONTRACT.syntheticWidthDrive
      : voice;
    ctx.lineWidth = 0.68 + edgeWidthVoice * 0.68;
    ctx.shadowColor = crimsonFor(energy, edgeAlpha * 0.72);
    ctx.shadowBlur = 3 + voice * 8;
    ctx.stroke();
  }

  function drawNativeNotchBody(ctx, width, apertureWidth, apertureHeight, energy, presence, options) {
    if (apertureHeight <= 0 || presence <= 0) return;
    const swell = options && typeof options.swell === 'number' ? options.swell : undefined;
    const geometry = nativeNotchGeometry(width, apertureWidth, apertureHeight, energy, presence, swell);
    const alpha = clamp01(options && typeof options.alpha === 'number' ? options.alpha : 1);
    const shouldDrawEdge = !options || options.drawEdge !== false;
    const breath = breathFactor(options && options.time, geometry.voice);

    ctx.save();
    ctx.globalAlpha = alpha;
    const glowGain = options && typeof options.glowGain === 'number' ? options.glowGain : 1;
    if (shouldDrawEdge) drawActivationHalo(ctx, geometry, energy, presence, breath, glowGain);
    traceNativeNotchBody(ctx, geometry);
    ctx.fillStyle = '#000';
    ctx.fill();
    if (shouldDrawEdge) drawActivationEdge(ctx, geometry, energy, presence, breath);
    ctx.restore();
  }

  function drawHistoryNotchBodies(ctx, history, width, apertureHeight, magnitude) {
    const historyFrames = historyFramesOf(history);
    if (!historyFrames.length || apertureHeight <= 0 || magnitude < 0.002) return;
    for (let index = historyFrames.length - 1; index >= 0; index--) {
      const alpha = Math.min(0.12, magnitude * 1.8) * Math.exp(-index * 0.52);
      if (alpha < 0.005) continue;
      const frame = historyFrames[index];
      drawNativeNotchBody(
        ctx,
        width,
        frame.apertureWidth,
        apertureHeight,
        typeof frame.energy === 'number' ? frame.energy : 0,
        frame.presence,
        {alpha, drawEdge: false}
      );
    }
  }

  function nowMs() {
    return global.performance && typeof global.performance.now === 'function'
      ? global.performance.now()
      : Date.now();
  }

  /// Frame cost book-keeping for the runtime: draw time per frame split by
  /// phase, and the gaps between animation frames. The native host reads it
  /// when the overlay hides (one log line per dictation) and the benchmark
  /// test reads it directly. A few performance.now() calls per frame.
  class FrameProfile {
    constructor() {
      this.reset();
    }

    reset() {
      this.frames = 0;
      this.totalMs = 0;
      this.maxMs = 0;
      this.over8 = 0;
      this.over16 = 0;
      this.gaps = 0;
      this.maxGapMs = 0;
      this.gapsOver25 = 0;
      this.gapsOver50 = 0;
      this.phases = {style: 0, blit: 0, body: 0, copy: 0};
    }

    noteGap(ms) {
      this.gaps++;
      if (ms > this.maxGapMs) this.maxGapMs = ms;
      if (ms > 25) this.gapsOver25++;
      if (ms > 50) this.gapsOver50++;
    }

    noteFrame(marks) {
      const total = marks.end - marks.start;
      this.frames++;
      this.totalMs += total;
      if (total > this.maxMs) this.maxMs = total;
      if (total > 8) this.over8++;
      if (total > 16) this.over16++;
      this.phases.style += marks.style - marks.start;
      this.phases.blit += marks.blit - marks.style;
      this.phases.body += marks.body - marks.blit;
      this.phases.copy += marks.end - marks.body;
    }

    summary() {
      const n = Math.max(1, this.frames);
      const round = (value) => Math.round(value * 100) / 100;
      return {
        frames: this.frames,
        meanMs: round(this.totalMs / n),
        maxMs: round(this.maxMs),
        over8: this.over8,
        over16: this.over16,
        gaps: this.gaps,
        maxGapMs: round(this.maxGapMs),
        gapsOver25: this.gapsOver25,
        gapsOver50: this.gapsOver50,
        styleMs: round(this.phases.style / n),
        blitMs: round(this.phases.blit / n),
        bodyMs: round(this.phases.body / n),
        copyMs: round(this.phases.copy / n)
      };
    }
  }

  class RuntimeRenderer {
    constructor(root) {
      this.root = root;
      this.profile = new FrameProfile();
      this.canvas = root.querySelector('[data-overlay-canvas]');
      this.messageNode = root.querySelector('[data-overlay-message]');
      this.ctx = this.canvas.getContext('2d', { alpha: true });
      this.stageState = createStageState();
      this.historyFrames = new HistoryRing(DESIGN.historySamples);
      this.state = {
        styleID: 'liquid_shadow',
        stateID: 'recording',
        rawLevel: 0,
        quantizedLevel: 0,
        apertureWidth: PREVIEW_ISLAND.width,
        apertureHeight: 0,
        visible: false,
        message: '',
        reduceMotion: false
      };
      this.refineElapsed = 0;
      this.meetingElapsed = 0;
      this.lastFrame = null;
      this.phaseElapsed = 0;
      this.smoothLevel = 0;
      this.swell = 0;
      this.swellVelocity = 0;
      this.presence = 0;
      this.transition = null;
      this.frameHandle = 0;
      this.running = false;
      this.lastRenderedState = null;
      this.resize();
      global.addEventListener('resize', () => this.resize());
    }

    applyNativeState(nextState) {
      const previousVisible = this.state.visible;
      const previousStyleID = this.state.styleID;
      const previousStateID = this.state.stateID;
      this.state = Object.assign({}, this.state, nextState);
      // Entering a state and coming back on screen are the same event as far as
      // the animation is concerned. Only the first was handled, so a second
      // meeting - or a second teaching pass - resumed the previous one's clock:
      // it arrived mid-pulse, at whatever brightness the last one ended on,
      // with its entry ramp already spent. Nothing about that looked like a
      // beginning.
      const becameVisible = !previousVisible && this.state.visible;
      if (this.state.stateID !== previousStateID || becameVisible) {
        this.enterState();
      }
      if (previousStyleID !== this.state.styleID || (!previousVisible && this.state.visible)) {
        this.historyFrames.reset();
        this.stageState.history = [];
        this.lastRenderedState = null;
      }
      if (previousVisible !== this.state.visible) {
        this.transition = {
          from: this.presence,
          to: this.state.visible ? 1 : 0,
          duration: (
            this.state.reduceMotion
              ? (this.state.visible ? MOTION_CONTRACT.reduceMotionEntryDurationMs : MOTION_CONTRACT.reduceMotionExitDurationMs)
              : (this.state.visible ? MOTION_CONTRACT.entryDurationMs : MOTION_CONTRACT.exitDurationMs)
          ) / 1000,
          // Out in both directions. 'in' on the way out is what made the
          // overlay hold still and then snap away; easing out means it starts
          // leaving at once and settles into nothing.
          curve: 'out',
          elapsed: 0
        };
      }
      drawMessage(this.messageNode, this.state.message);
      if (this.state.visible || this.presence > 0.001) {
        this.start();
      }
      if (!this.state.visible && this.presence <= 0.001) {
        this.stop();
      }
    }

    resize() {
      const rect = this.canvas.getBoundingClientRect();
      const dpr = Math.min(2, global.devicePixelRatio || 1);
      this.canvas.width = Math.max(1, Math.round(rect.width * dpr));
      this.canvas.height = Math.max(1, Math.round(rect.height * dpr));
      this.ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    }

    /// Everything that has to be true on the first frame of a state: clocks at
    /// zero, no leftover history, and a notch-only state already lit at its
    /// floor. Climbing from black would spend the first tenth of a second
    /// looking like nothing happened.
    enterState() {
      this.refineElapsed = 0;
      this.meetingElapsed = 0;
      this.phaseElapsed = 0;
      if (!isNotchOnlyState(this.state.stateID)) return;

      this.historyFrames.reset();
      this.stageState.history = [];
      this.lastRenderedState = null;
      let floor;
      switch (this.state.stateID) {
        case 'refining': floor = MOTION_CONTRACT.refineFloor; break;
        case 'meeting': floor = MOTION_CONTRACT.meetingFloor; break;
        case 'learning': floor = MOTION_CONTRACT.learningFloor; break;
        default: floor = MOTION_CONTRACT.meetingSummaryFloor; break;
      }
      this.smoothLevel = Math.max(this.smoothLevel, floor);
      this.swell = Math.max(this.swell, expoOut(this.smoothLevel));
      this.swellVelocity = 0;
    }

    start() {
      if (this.running) return;
      this.running = true;
      this.lastFrame = null;
      this.frameHandle = global.requestAnimationFrame((ts) => this.tick(ts));
    }

    stop() {
      if (!this.running) return;
      this.running = false;
      global.cancelAnimationFrame(this.frameHandle);
      this.frameHandle = 0;
    }

    /// A damped spring on the notch geometry only. The smoothed level already
    /// tracks the microphone; the spring adds the small overshoot that makes an
    /// opening notch feel physical instead of interpolated. Reduce-motion skips
    /// it and follows the level directly.
    advanceSwell(dt) {
      const target = expoOut(this.smoothLevel);
      if (this.state.reduceMotion) {
        this.swell = target;
        this.swellVelocity = 0;
        return;
      }
      const omega = MOTION_CONTRACT.notchSpringOmega;
      const acceleration = omega * omega * (target - this.swell)
          - 2 * MOTION_CONTRACT.notchSpringDamping * omega * this.swellVelocity;
      this.swellVelocity += acceleration * dt;
      this.swell = Math.max(0, Math.min(MOTION_CONTRACT.notchSpringCeiling, this.swell + this.swellVelocity * dt));
    }

    tick(ts) {
      if (!this.running) return;
      // Counted so the native host can tell a stalled loop from a running
      // one: the owner reports the animation vanishing, and until now the
      // host only ever learned about a dead web process, never a frozen one.
      this.frameCount = (this.frameCount || 0) + 1;
      if (this.lastFrame != null) this.profile.noteGap(ts - this.lastFrame);
      const dt = this.lastFrame == null ? 1 / 60 : Math.min(0.05, (ts - this.lastFrame) / 1000);
      this.lastFrame = ts;
      this.phaseElapsed += dt;

      let target;
      if (this.state.stateID === 'processing') {
        target = processingEnergy(this.phaseElapsed);
      } else if (this.state.stateID === 'refining') {
        this.refineElapsed += dt;
        target = refineEnergy(this.refineElapsed);
      } else if (this.state.stateID === 'meeting') {
        this.meetingElapsed += dt;
        target = meetingEnergy(this.meetingElapsed);
      } else if (this.state.stateID === 'meeting_summarizing') {
        this.meetingElapsed += dt;
        target = meetingSummaryEnergy(this.meetingElapsed);
      } else if (this.state.stateID === 'learning') {
        this.meetingElapsed += dt;
        target = learningEnergy(this.meetingElapsed);
      } else {
        target = clamp01(this.state.rawLevel);
      }
      const smoothing = target > this.smoothLevel ? timeConstantAlpha(dt, ATTACK_TAU) : timeConstantAlpha(dt, RELEASE_TAU);
      this.smoothLevel += (target - this.smoothLevel) * smoothing;
      this.advanceSwell(dt);

      if (this.transition) {
        this.transition.elapsed = Math.min(this.transition.duration, this.transition.elapsed + dt);
        const progress = this.transition.duration === 0 ? 1 : clamp01(this.transition.elapsed / this.transition.duration);
        const eased = this.transition.curve === 'out' ? expoOut(progress) : expoIn(progress);
        this.presence = mix(this.transition.from, this.transition.to, eased);
        if (progress >= 1) {
          this.presence = this.transition.to;
          this.transition = null;
        }
      } else {
        this.presence = this.state.visible ? 1 : 0;
      }

      this.renderCurrentFrame();
      if (!this.state.visible && this.presence <= 0.001) {
        this.stop();
        return;
      }
      this.frameHandle = global.requestAnimationFrame((nextTs) => this.tick(nextTs));
    }

    /// The frame cost since the last reset, by phase. `reset` starts a new
    /// window, so the host gets one window per dictation.
    frameStats(reset = false) {
      const summary = this.profile.summary();
      if (reset) this.profile.reset();
      return summary;
    }

    renderCurrentFrame() {
      const marks = {start: nowMs()};
      const stage = this.stageState;
      const ctx = stage.ctx;
      const energy = quantizedUnit(this.smoothLevel);
      const renderTime = this.state.stateID === 'processing' ? -this.phaseElapsed : this.phaseElapsed;
      const currentState = { energy, presence: this.presence };
      const motionMagnitude = transitionMagnitude(this.lastRenderedState, currentState);
      const rect = this.canvas.getBoundingClientRect();
      const apertureWidth = Math.max(1, Number(this.state.apertureWidth) || PREVIEW_ISLAND.width);
      const apertureHeight = Math.max(0, Math.min(rect.height - 1, Number(this.state.apertureHeight) || 0));
      const animationHeight = Math.max(1, rect.height - apertureHeight);

      const refining = isNotchOnlyState(this.state.stateID);
      if (this.state.stateID === 'refining') {
        activePalette = 'refine';
      } else if (this.state.stateID === 'learning') {
        activePalette = 'learning';
      } else if (refining) {
        activePalette = this.state.stateID === 'meeting_summarizing' ? 'meeting_bright' : 'meeting';
      } else {
        activePalette = 'voice';
      }
      useApertureWidth(apertureWidth, rect.width);
      useOutputGeometry(
        stage,
        rect.width,
        rect.height,
        apertureHeight,
        Math.max(0, Math.min(MOTION_CONTRACT.notchSpringCeiling, this.swell)) * this.presence
      );
      this.ctx.clearRect(0, 0, rect.width, rect.height);

      // While the model is thinking there is no waveform: nothing is being
      // listened to. The notch alone carries the state, so the whole style layer
      // is skipped rather than dimmed.
      if (!refining) {
        ctx.clearRect(0, 0, stage.canvas.width, stage.canvas.height);
        renderStyle(stage, this.state.styleID, renderTime, energy, this.presence, apertureHeight <= 0, elementsFor(this.state));
        marks.style = nowMs();

        this.ctx.save();
        this.ctx.translate(0, apertureHeight);
        if (!this.state.reduceMotion) {
          drawHistoryFrames(
            this.ctx,
            this.historyFrames,
            rect.width,
            animationHeight,
            false,
            motionMagnitude
          );
        }
        blitStage(
          this.ctx,
          stage.canvas,
          rect.width,
          animationHeight,
          false,
          this.state.styleID,
          this.presence,
          apertureWidth
        );
        this.ctx.restore();
        drawHistoryNotchBodies(
          this.ctx,
          this.historyFrames,
          rect.width,
          apertureHeight,
          motionMagnitude
        );
      }
      if (marks.style === undefined) marks.style = nowMs();
      marks.blit = nowMs();
      // On a screen without a physical notch there is no body to light, so the
      // refining state draws a shallow pill instead of nothing at all.
      const bodyHeight = refining && apertureHeight <= 0 ? 12 : apertureHeight;
      // The summary phase is meant to read as "bigger", and the black body can
      // only widen by a few pixels before it stops looking like the notch. So
      // the growth goes into the light instead.
      // Summarising is bigger than recording, and it breathes. Modulating only
      // the colour energy gave a 5% swing, which is not a pulse anyone sees, so
      // the size of the glow swings with it: measured 1.4x to 2.4x.
      let glowGain = 1;
      if (this.state.stateID === 'learning') {
        // Same trick as the summary pulse: colour alone swings too little to be
        // seen, so the size of the light swings with it.
        const entry = smootherstep(clamp01(this.meetingElapsed / 0.8));
        const swing = 0.5 + 0.5 * Math.sin(
          this.meetingElapsed * MOTION_CONTRACT.learningPulseHz * 2 * Math.PI - Math.PI / 2
        );
        glowGain = 1 + entry * (0.2 + 0.7 * swing);
      } else if (this.state.stateID === 'meeting_summarizing') {
        const entry = smootherstep(clamp01(this.meetingElapsed / 0.6));
        const swing = 0.5 + 0.5 * Math.sin(
          this.meetingElapsed * MOTION_CONTRACT.meetingPulseHz * 2 * Math.PI - Math.PI / 2
        );
        glowGain = 1 + entry * (0.4 + 1.0 * swing);
      }
      drawNativeNotchBody(
        this.ctx,
        rect.width,
        apertureWidth,
        bodyHeight,
        energy,
        this.presence,
        {swell: this.swell, time: this.phaseElapsed, glowGain}
      );
      marks.body = nowMs();
      if (!refining) {
        pushHistoryFrame(
          this.historyFrames,
          stage.canvas,
          this.state.styleID,
          this.presence,
          apertureWidth,
          energy
        );
      }
      marks.end = nowMs();
      this.profile.noteFrame(marks);
      activePalette = 'voice';
      this.lastRenderedState = currentState;
    }
  }

  class PreviewCardRenderer {
    constructor(canvas, styleID, getMode) {
      this.canvas = canvas;
      this.styleID = styleID;
      this.getMode = getMode;
      this.ctx = canvas.getContext('2d', { alpha: true });
      this.stageState = createStageState();
      this.historyFrames = [];
      this.lastFrame = null;
      this.phaseElapsed = 0;
      this.smoothLevel = 0;
      this.presence = 1;
      this.resize();
      global.addEventListener('resize', () => this.resize());
    }

    resize() {
      const rect = this.canvas.getBoundingClientRect();
      const dpr = Math.min(2, global.devicePixelRatio || 1);
      this.canvas.width = Math.max(1, Math.round(rect.width * dpr));
      this.canvas.height = Math.max(1, Math.round(rect.height * dpr));
      this.ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    }

    render(ts) {
      const dt = this.lastFrame == null ? 1 / 60 : Math.min(0.05, (ts - this.lastFrame) / 1000);
      this.lastFrame = ts;
      this.phaseElapsed += dt;

      const mode = this.getMode();
      const target = demoVoice(this.phaseElapsed, mode);
      const smoothing = target > this.smoothLevel ? timeConstantAlpha(dt, ATTACK_TAU) : timeConstantAlpha(dt, RELEASE_TAU);
      this.smoothLevel += (target - this.smoothLevel) * smoothing;
      const energy = quantizedUnit(this.smoothLevel);
      const presence = 1;
      const renderTime = mode === 'processing' ? -this.phaseElapsed : this.phaseElapsed;
      const rect = this.canvas.getBoundingClientRect();
      const stage = this.stageState;

      useApertureWidth(PREVIEW_ISLAND.width, DESIGN.width);
      stage.ctx.clearRect(0, 0, stage.canvas.width, stage.canvas.height);
      renderStyle(stage, this.styleID, renderTime, energy, presence);
      notch(stage.ctx, DESIGN.width, energy);

      this.ctx.clearRect(0, 0, rect.width, rect.height);
      blitStage(
        this.ctx,
        stage.canvas,
        rect.width,
        rect.height,
        true,
        this.styleID,
        presence,
        PREVIEW_ISLAND.width
      );
      pushHistoryFrame(
        this.historyFrames,
        stage.canvas,
        this.styleID,
        presence,
        PREVIEW_ISLAND.width,
        energy
      );
    }
  }

  function hashPixels(canvas) {
    const ctx = canvas.getContext('2d', { alpha: true });
    const data = ctx.getImageData(0, 0, canvas.width, canvas.height).data;
    let hash = 2166136261;
    for (let index = 0; index < data.length; index += 4) {
      hash ^= data[index];
      hash = Math.imul(hash, 16777619);
      hash ^= data[index + 1];
      hash = Math.imul(hash, 16777619);
      hash ^= data[index + 2];
      hash = Math.imul(hash, 16777619);
      hash ^= data[index + 3];
      hash = Math.imul(hash, 16777619);
    }
    return (hash >>> 0).toString(16).padStart(8, '0');
  }

  function pixelStats(canvas) {
    const ctx = canvas.getContext('2d', { alpha: true });
    const data = ctx.getImageData(0, 0, canvas.width, canvas.height).data;
    let alphaPixelCount = 0;
    let alphaSum = 0;
    let leftMax = 0;
    let rightMax = 0;
    let bottomMax = 0;
    let lowerTailAlphaPixelCount = 0;
    let topCenterDarkPixelCount = 0;
    let darkNotchMinX = canvas.width;
    let darkNotchMaxX = -1;
    let darkNotchMaxY = -1;
    const lowerTailStart = Math.floor(canvas.height * 0.86);
    for (let index = 3; index < data.length; index += 4) {
      const alpha = data[index];
      if (alpha > 0) alphaPixelCount += 1;
      alphaSum += alpha;
      const pixelIndex = (index - 3) / 4;
      const y = Math.floor(pixelIndex / canvas.width);
      const x = pixelIndex % canvas.width;
      if (y >= lowerTailStart && alpha > 0) lowerTailAlphaPixelCount += 1;
      if (
        y < Math.ceil(canvas.height * 0.18) &&
        alpha > 220 && data[index - 3] < 48 && data[index - 2] < 48 && data[index - 1] < 48
      ) {
        topCenterDarkPixelCount += 1;
        darkNotchMinX = Math.min(darkNotchMinX, x);
        darkNotchMaxX = Math.max(darkNotchMaxX, x);
        darkNotchMaxY = Math.max(darkNotchMaxY, y);
      }
    }
    for (let y = 0; y < canvas.height; y++) {
      leftMax = Math.max(leftMax, data[(y * canvas.width) * 4 + 3]);
      rightMax = Math.max(rightMax, data[(y * canvas.width + canvas.width - 1) * 4 + 3]);
    }
    const bottomOffset = (canvas.height - 1) * canvas.width * 4;
    for (let x = 0; x < canvas.width; x++) {
      bottomMax = Math.max(bottomMax, data[bottomOffset + x * 4 + 3]);
    }
    return {
      alphaPixelCount,
      alphaSum,
      lowerTailAlphaPixelCount,
      topCenterDarkPixelCount,
      darkNotchWidth: darkNotchMaxX >= darkNotchMinX ? darkNotchMaxX - darkNotchMinX + 1 : 0,
      darkNotchDepth: darkNotchMaxY + 1,
      borderAlpha: { leftMax, rightMax, bottomMax }
    };
  }

  function snapshot(config) {
    const styleID = STYLE_IDS.includes(config && config.styleID) ? config.styleID : 'liquid_shadow';
    const elements = elementsFor(config);
    const visible = !config || config.visible !== false;
    const stateID = config && config.stateID === 'processing' ? 'processing' : 'recording';
    const rawLevel = clamp01(config && typeof config.rawLevel === 'number' ? config.rawLevel : 0.7);
    const time = typeof config?.time === 'number' ? config.time : 1.25;
    const presence = clamp01(typeof config?.presence === 'number' ? config.presence : (visible ? 1 : 0));
    const includeNotch = Boolean(config && config.includeNotch);
    const outputWidth = Math.max(1, Math.round(config && config.width ? config.width : DESIGN.width));
    const outputHeight = Math.max(1, Math.round(config && config.height ? config.height : (includeNotch ? DESIGN.stageHeight : 184)));
    const apertureHeight = Math.max(0, Math.min(outputHeight - 1, Number(config && config.apertureHeight) || 0));
    const apertureWidth = Math.max(
      1,
      Number(config && config.apertureWidth) || (includeNotch ? PREVIEW_ISLAND.width : outputWidth / 2.6)
    );

    const stage = createStageState();
    const energy = quantizedUnit(stateID === 'processing' ? processingEnergy(time) : rawLevel);
    const renderTime = stateID === 'processing' ? -time : time;
    useApertureWidth(apertureWidth, outputWidth);
    useOutputGeometry(stage, outputWidth, outputHeight, includeNotch ? 0 : apertureHeight, expoOut(energy) * presence);
    stage.ctx.clearRect(0, 0, stage.canvas.width, stage.canvas.height);
    renderStyle(stage, styleID, renderTime, energy, presence, apertureHeight <= 0, elements);
    if (includeNotch) {
      notch(stage.ctx, DESIGN.width, energy);
    }

    const output = createCanvas(outputWidth, outputHeight);
    const ctx = output.getContext('2d', { alpha: true });
    if (apertureHeight > 0 && !includeNotch) {
      ctx.save();
      ctx.translate(0, apertureHeight);
      blitStage(ctx, stage.canvas, outputWidth, outputHeight - apertureHeight, false, styleID, presence, apertureWidth);
      ctx.restore();
      drawNativeNotchBody(ctx, outputWidth, apertureWidth, apertureHeight, energy, presence);
    } else {
      blitStage(ctx, stage.canvas, outputWidth, outputHeight, includeNotch, styleID, presence, apertureWidth);
    }
    const result = {
      styleID: styleID,
      elements: elements,
      stateID: stateID,
      rawLevel: rawLevel,
      quantizedLevel: quantizeLevel(stateID === 'processing' ? processingEnergy(time) : rawLevel),
      visible: visible,
      presence: presence,
      transitionHistorySamples: DESIGN.historySamples,
      metrics: STYLE_CONTRACTS[styleID],
      pixelHash: hashPixels(output),
      pixelStats: pixelStats(output)
    };
    if (config && config.includeDataURL) {
      result.pngDataURL = output.toDataURL('image/png');
    }
    return result;
  }

  function createPreviewDashboard(doc) {
    const documentRef = doc || global.document;
    let mode = 'listening';
    const renderers = Array.from(documentRef.querySelectorAll('[data-overlay-style]')).map((canvas) => {
      return new PreviewCardRenderer(canvas, canvas.getAttribute('data-overlay-style'), () => mode);
    });

    const listeningButton = documentRef.querySelector('[data-overlay-mode="listening"]');
    const processingButton = documentRef.querySelector('[data-overlay-mode="processing"]');
    const updateButtons = function () {
      if (listeningButton) listeningButton.classList.toggle('active', mode === 'listening');
      if (processingButton) processingButton.classList.toggle('active', mode === 'processing');
    };

    if (listeningButton) listeningButton.addEventListener('click', function () {
      mode = 'listening';
      updateButtons();
    });
    if (processingButton) processingButton.addEventListener('click', function () {
      mode = 'processing';
      updateButtons();
    });
    updateButtons();

    function frame(ts) {
      for (const renderer of renderers) renderer.render(ts);
      global.requestAnimationFrame(frame);
    }
    global.requestAnimationFrame(frame);

    return {
      setMode(nextMode) {
        mode = nextMode === 'processing' ? 'processing' : 'listening';
        updateButtons();
      }
    };
  }

  global.OverlayCore = Object.freeze({
    motionContract: MOTION_CONTRACT,
    styleIDs: STYLE_IDS,
    styleContracts: STYLE_CONTRACTS,
    glowIDs: GLOW_IDS,
    textureIDs: TEXTURE_IDS,
    createRuntimeRenderer(root) {
      return new RuntimeRenderer(root);
    },
    createPreviewDashboard(doc) {
      return createPreviewDashboard(doc);
    },
    previewPresence(time) {
      return previewPresence(time);
    },
    nativeNotchGeometry(width, apertureWidth, apertureHeight, energy, presence) {
      return nativeNotchGeometry(width, apertureWidth, apertureHeight, energy, presence);
    },
    snapshot(config) {
      return snapshot(config || {});
    }
  });
})(window);
