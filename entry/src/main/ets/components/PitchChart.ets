import {
  HIGH_MIDI, LOW_MIDI, PitchCurve, pitchRuns, PitchSample
} from '../domain/timeline/PitchTrace';
import { midiToScientificNoteName } from '../services/piano/PianoKeyMap';

export const PITCH_BLUE: string = '#168DFB';
// Canvas 默认单位是 vp（LengthMetricsUnit.DEFAULT），绘制坐标与字号都用 vp，
// 字号必须在 font 字符串里显式写 vp，写 px 会按物理像素渲染，导致高密度屏上过小。
export const LABEL_GUTTER: number = 30;
export const CHART_TOP_PADDING: number = 12;
export const CHART_BOTTOM_PADDING: number = 30;
// 默认只露出 1.5 个八度（18 个半音），上下留出可缩放/平移的余量。
export const DEFAULT_PITCH_SPAN: number = 18;
export const MIN_PITCH_SPAN: number = 6;
export const MAX_PITCH_SPAN: number = HIGH_MIDI - LOW_MIDI;
const TIME_LABEL_FONT_SIZE: number = 12;
// 轨迹 = 「亮芯 + 渐隐柔光」的多层同心描边，沿同一条贝塞尔路径描，半径由内向外递增、透明度递减。
// 为什么不用圆点链：圆点密集重叠后内部必然饱和成一整条实心带、边界只剩 1px 抗锯齿；
// 实测原 App 参考图剖面是「中心 ~240，向外 3px 内 200→147→20」的渐隐边，
// 圆点链在数学上做不出这个剖面，所以改为分层描边（几何上仍是同一条曲线）。
// 半径单位 vp，最外层即轨迹可见边界（默认 2.1vp，合计约 4.2vp 宽 ≈ 原 App 的 dp(2*粗细) 半径）。
// 透明度按实测参考图剖面拟合：中心 1.0，向外依次 0.86 / 0.72 / 0.53 / 0.31 / 0.12。
const TRACE_LAYER_RADIUS: number[] = [1.3, 1.45, 1.6, 1.75, 1.95, 2.1];
const TRACE_LAYER_ALPHA: number[] = [1, 0.5, 0.37, 0.32, 0.22, 0.12];
// 跳音淡化：相邻采样跨度 >= 6 个半音时整段压淡，形成原 App 那种很细的拉丝。
const TRACE_JUMP_SEMITONES: number = 6;
const TRACE_JUMP_ALPHA: number = 0.5;
// 采样点之间的小缺口（检测器偶发丢帧）用极细的引线补上，避免画面碎成一串珠子；
// 超过这个时长就当成真停顿，保持断开。一帧约 46ms，这里允许跨约 4 帧。
const TRACE_BRIDGE_SECONDS: number = 0.18;
const TRACE_BRIDGE_WIDTH: number = 1;
const TRACE_BRIDGE_ALPHA: number = 0.42;
// 时间标签允许的最小像素间距：小于它文字必然重叠，标签按整数倍跳着标（竖线仍是 1 秒一格）。
const TIME_LABEL_MIN_CELL: number = TIME_LABEL_FONT_SIZE * 2;
// 标签可用的跳格倍数（秒）。
const TIME_STEPS: number[] = [1, 2, 5, 10, 15, 30, 60, 120, 300];
const NOTE_LABEL_FONT_MAX: number = 12;
const NOTE_LABEL_FONT_MIN: number = 9;
// 行距不够时只标 C，留够空间时把可见半音全部标出来。
const NOTE_LABEL_MIN_GAP: number = 9;

/** Colors needed by the pitch trace chart, resolved per theme. */
export interface ChartPalette {
  background: string;
  gridLine: string;
  dashLine: string;
  label: string;
  trace: string;
  heldNote: string;
  cursor: string;
  cursorDot: string;
  guideLine: string;
  sliderTrack: string;
}

const DARK_PALETTE: ChartPalette = {
  background: '#171C22',
  gridLine: 'rgba(184,203,224,0.13)',
  dashLine: 'rgba(184,203,224,0.14)',
  label: '#B9C5D4',
  trace: PITCH_BLUE,
  heldNote: '#A855F7',
  cursor: '#DCE5EE',
  cursorDot: '#EAF1F8',
  guideLine: 'rgba(220,229,238,0.42)',
  sliderTrack: '#394451'
};

const LIGHT_PALETTE: ChartPalette = {
  background: '#FFFFFF',
  gridLine: 'rgba(60,60,67,0.13)',
  dashLine: 'rgba(60,60,67,0.13)',
  label: '#4C5765',
  trace: '#0A6FD8',
  heldNote: '#8E3FD1',
  cursor: '#31363D',
  cursorDot: '#1D1D1F',
  guideLine: 'rgba(49,54,61,0.4)',
  sliderTrack: '#D3D7DE'
};

export function chartPalette(dark: boolean): ChartPalette {
  return dark ? DARK_PALETTE : LIGHT_PALETTE;
}

/** 白键音（C D E F G A B）用实线，黑键半音用虚线。 */
function isWhiteKey(midi: number): boolean {
  const semitone: number = ((midi % 12) + 12) % 12;
  return semitone === 0 || semitone === 2 || semitone === 4 || semitone === 5 ||
    semitone === 7 || semitone === 9 || semitone === 11;
}

export class PitchChart {
  private readonly ctx: CanvasRenderingContext2D;
  private readonly center: number;
  private readonly span: number;
  private readonly width: number;
  private readonly top: number;
  private readonly bottom: number;
  private readonly pitchCenter: number;
  private readonly pitchSpan: number;
  private readonly palette: ChartPalette;

  constructor(context: CanvasRenderingContext2D, center: number, span: number,
    pitchCenter: number, pitchSpan: number, dark: boolean = true) {
    this.ctx = context;
    this.center = center;
    this.span = span;
    this.palette = chartPalette(dark);
    this.width = context.width - LABEL_GUTTER * 2;
    this.top = CHART_TOP_PADDING;
    this.bottom = context.height - CHART_BOTTOM_PADDING;
    this.pitchSpan = Math.max(1, pitchSpan);
    this.pitchCenter = pitchCenter;
  }

  private x(time: number): number {
    return this.ctx.width / 2 + (time - this.center) * this.width / this.span;
  }

  private y(midi: number): number {
    const topMidi: number = this.pitchCenter + this.pitchSpan / 2;
    return this.top + (topMidi - midi) / this.pitchSpan * (this.bottom - this.top);
  }

  private firstVisibleMidi(): number {
    return Math.max(LOW_MIDI, Math.ceil(this.pitchCenter - this.pitchSpan / 2) - 1);
  }

  private lastVisibleMidi(): number {
    return Math.min(HIGH_MIDI, Math.floor(this.pitchCenter + this.pitchSpan / 2) + 1);
  }

  draw(samples: PitchSample[]): number | undefined {
    const ctx = this.ctx;
    ctx.clearRect(0, 0, ctx.width, ctx.height);
    if (this.width <= 0 || this.bottom <= this.top) {
      return undefined;
    }
    ctx.save();
    ctx.fillStyle = this.palette.background;
    ctx.fillRect(0, 0, ctx.width, ctx.height);
    this.drawGrid();
    this.drawNoteNames();
    const runs: PitchSample[][] = pitchRuns(samples);
    ctx.save();
    ctx.beginPath();
    ctx.rect(LABEL_GUTTER, this.top - 3, this.width, this.bottom - this.top + 6);
    ctx.clip();
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';
    const current = this.drawTrace(runs);
    ctx.restore();
    this.drawCursor(current);
    ctx.restore();
    return current;
  }

  private drawGrid(): void {
    const ctx = this.ctx;
    const left: number = LABEL_GUTTER;
    const right: number = ctx.width - LABEL_GUTTER;
    const firstMidi: number = this.firstVisibleMidi();
    const lastMidi: number = this.lastVisibleMidi();

    // 可见的半音行：白键行用实线，黑键半音行用虚线（参照视觉示例的 minor 处理）。
    ctx.strokeStyle = this.palette.gridLine;
    ctx.lineWidth = 0.7;
    ctx.beginPath();
    for (let midi: number = firstMidi; midi <= lastMidi; midi++) {
      if (!isWhiteKey(midi)) {
        continue;
      }
      const y: number = this.y(midi);
      if (y < this.top || y > this.bottom) {
        continue;
      }
      ctx.moveTo(left, y);
      ctx.lineTo(right, y);
    }
    ctx.stroke();

    ctx.strokeStyle = this.palette.gridLine;
    ctx.lineWidth = 0.7;
    ctx.setLineDash([3, 4]);
    ctx.beginPath();
    for (let midi: number = firstMidi; midi <= lastMidi; midi++) {
      if (isWhiteKey(midi)) {
        continue;
      }
      const y: number = this.y(midi);
      if (y < this.top || y > this.bottom) {
        continue;
      }
      ctx.moveTo(left, y);
      ctx.lineTo(right, y);
    }
    ctx.stroke();
    ctx.setLineDash([]);

    // 时间网格：固定 1 秒一格（与原 App 一致，竖虚线间距就是 1 秒，不随缩放改单位）。
    // 只有极端缩放下才按整数倍抽稀，防止一帧画上千条竖线。
    let stepSeconds: number = 1;
    while (this.width / this.span * stepSeconds < 2 || this.span / stepSeconds > 400) {
      stepSeconds *= 2;
    }
    const cellWidth: number = stepSeconds * this.width / this.span;
    // 1 秒一格挤到放不下文字时，标签按整数倍跳着标，竖线密度不变。
    const labelEvery: number = Math.max(1, Math.round(this.chooseLabelStep(cellWidth) / stepSeconds));
    const first: number = Math.max(0, Math.ceil((this.center - this.span / 2) / stepSeconds));
    const last: number = Math.floor((this.center + this.span / 2) / stepSeconds);
    ctx.font = TIME_LABEL_FONT_SIZE.toString() + 'vp sans-serif';
    ctx.textBaseline = 'middle';
    ctx.textAlign = 'center';
    ctx.fillStyle = this.palette.label;
    ctx.strokeStyle = this.palette.dashLine;
    ctx.setLineDash([3, 5]);
    ctx.beginPath();
    for (let index: number = first; index <= last; index++) {
      const seconds: number = index * stepSeconds;
      const x: number = this.x(seconds);
      ctx.moveTo(x, this.top);
      ctx.lineTo(x, this.bottom);
      if (index % labelEvery === 0) {
        ctx.fillText(seconds.toFixed(0) + 's', x, ctx.height - 15,
          Math.min(2 * LABEL_GUTTER - 4, cellWidth * labelEvery - 2));
      }
    }
    ctx.stroke();
    ctx.setLineDash([]);
  }

  /** 一秒一格太窄时，标签跳着标，保证相邻文字之间至少留出 TIME_LABEL_MIN_CELL。 */
  private chooseLabelStep(cellWidth: number): number {
    if (cellWidth <= 0) {
      return 1;
    }
    for (let index: number = 0; index < TIME_STEPS.length; index++) {
      if (TIME_STEPS[index] * cellWidth >= TIME_LABEL_MIN_CELL) {
        return TIME_STEPS[index];
      }
    }
    return TIME_STEPS[TIME_STEPS.length - 1];
  }

  private drawNoteNames(): void {
    const ctx = this.ctx;
    const spacing: number = (this.bottom - this.top) / this.pitchSpan;
    const labelAll: boolean = spacing >= NOTE_LABEL_MIN_GAP;
    const size: number = Math.min(NOTE_LABEL_FONT_MAX,
      Math.max(NOTE_LABEL_FONT_MIN, (labelAll ? spacing : spacing * 12) - 4));
    ctx.font = size.toFixed(1) + 'vp sans-serif';
    ctx.fillStyle = this.palette.label;
    ctx.textBaseline = 'middle';
    for (let midi: number = this.firstVisibleMidi(); midi <= this.lastVisibleMidi(); midi++) {
      if (!labelAll && midi % 12 !== 0) {
        continue;
      }
      const y: number = this.y(midi);
      if (y < this.top || y > this.bottom) {
        continue;
      }
      const name = midiToScientificNoteName(midi) ?? '';
      ctx.textAlign = 'left';
      ctx.fillText(name, 1, y);
      ctx.textAlign = 'right';
      ctx.fillText(name, ctx.width - 1, y);
    }
  }

  private drawTrace(runs: PitchSample[][]): number | undefined {
    const ctx = this.ctx;
    const outer: number = TRACE_LAYER_RADIUS[TRACE_LAYER_RADIUS.length - 1];
    const leftLimit: number = LABEL_GUTTER - outer;
    const rightLimit: number = ctx.width - LABEL_GUTTER + outer;
    const topLimit: number = this.top - outer;
    const bottomLimit: number = this.bottom + outer;
    let current: number | undefined = undefined;
    ctx.fillStyle = this.palette.trace;
    ctx.strokeStyle = this.palette.trace;
    ctx.globalAlpha = 1;
    // 先把可见段拍平成指令流（每段 9 个数：是否要断开 + 起点 + 两个控制点 + 终点），
    // 之后每一层描边直接回放，避免 6 层重复构建路径和曲线对象。
    const normal: number[] = [];
    const jumps: number[] = [];
    for (const run of runs) {
      if (run.length === 1) {
        const x: number = this.x(run[0].time);
        const y: number = this.y(run[0].midi);
        if (x >= leftLimit && x <= rightLimit && y >= topLimit && y <= bottomLimit) {
          ctx.beginPath();
          ctx.arc(x, y, TRACE_LAYER_RADIUS[0], 0, 2 * Math.PI);
          ctx.fill();
        }
        if (run[0].time === this.center) {
          current = run[0].midi;
        }
        continue;
      }
      let openNormal: boolean = false;
      let openJump: boolean = false;
      for (let i: number = 0; i < run.length - 1; i++) {
        const curve = new PitchCurve(run, i);
        if (curve.from.time <= this.center && this.center <= curve.to.time) {
          current = curve.midiAt(this.center);
        }
        const jump: boolean = Math.abs(curve.to.midi - curve.from.midi) >= TRACE_JUMP_SEMITONES;
        if (jump) {
          openNormal = false;
        } else {
          openJump = false;
        }
        const left: number = this.x(curve.from.time);
        const right: number = this.x(curve.to.time);
        const fromY: number = this.y(curve.from.midi);
        const toY: number = this.y(curve.to.midi);
        const c1y: number = this.y(curve.first);
        const c2y: number = this.y(curve.second);
        // 视窗裁剪：曲线一定落在四个控制点的凸包里，整体在可视区外就跳过。
        if (Math.max(left, right) < leftLimit || Math.min(left, right) > rightLimit ||
          Math.max(fromY, c1y, c2y, toY) < topLimit ||
          Math.min(fromY, c1y, c2y, toY) > bottomLimit) {
          openNormal = false;
          openJump = false;
          continue;
        }
        const third: number = (right - left) / 3;
        const target: number[] = jump ? jumps : normal;
        const open: boolean = jump ? openJump : openNormal;
        target.push(open ? 0 : 1, left, fromY, left + third, c1y, right - third, c2y, right, toY);
        if (jump) {
          openJump = true;
        } else {
          openNormal = true;
        }
      }
    }
    // 由内向外逐层描边：越外越淡，叠出亮芯 + 柔光的剖面。
    for (let layer: number = 0; layer < TRACE_LAYER_RADIUS.length; layer++) {
      ctx.lineWidth = TRACE_LAYER_RADIUS[layer] * 2;
      ctx.globalAlpha = TRACE_LAYER_ALPHA[layer];
      this.strokeTrace(normal);
      if (layer === 0) {
        // 跳音段只画一次细线：原 App 里它们就是很淡的细拉丝，不需要柔光。
        ctx.globalAlpha = TRACE_JUMP_ALPHA;
        this.strokeTrace(jumps);
      }
    }
    // 相邻段之间的小缺口用一根细线连起来，让零散的采样点看起来是一条连续轨迹。
    ctx.globalAlpha = TRACE_BRIDGE_ALPHA;
    ctx.lineWidth = TRACE_BRIDGE_WIDTH;
    ctx.beginPath();
    let hasBridge: boolean = false;
    for (let index: number = 1; index < runs.length; index++) {
      const previous: PitchSample[] = runs[index - 1];
      const next: PitchSample[] = runs[index];
      if (previous.length === 0 || next.length === 0) {
        continue;
      }
      const from: PitchSample = previous[previous.length - 1];
      const to: PitchSample = next[0];
      const gap: number = to.time - from.time;
      if (gap <= 0 || gap > TRACE_BRIDGE_SECONDS) {
        continue;
      }
      const fromX: number = this.x(from.time);
      const toX: number = this.x(to.time);
      const fromY: number = this.y(from.midi);
      const toY: number = this.y(to.midi);
      if (Math.max(fromX, toX) < leftLimit || Math.min(fromX, toX) > rightLimit ||
        Math.max(fromY, toY) < topLimit || Math.min(fromY, toY) > bottomLimit) {
        continue;
      }
      ctx.moveTo(fromX, fromY);
      ctx.lineTo(toX, toY);
      hasBridge = true;
    }
    if (hasBridge) {
      ctx.stroke();
    }
    ctx.globalAlpha = 1;
    return current;
  }

  /** 回放拍平后的指令流并描边，线宽/透明度由调用方设定。 */
  private strokeTrace(flat: number[]): void {
    if (flat.length === 0) {
      return;
    }
    const ctx = this.ctx;
    ctx.beginPath();
    for (let i: number = 0; i < flat.length; i += 9) {
      if (flat[i] === 1) {
        ctx.moveTo(flat[i + 1], flat[i + 2]);
      }
      ctx.bezierCurveTo(flat[i + 3], flat[i + 4], flat[i + 5], flat[i + 6], flat[i + 7], flat[i + 8]);
    }
    ctx.stroke();
  }

  private drawCursor(midi?: number): void {
    const ctx = this.ctx;
    const center: number = ctx.width / 2;
    ctx.strokeStyle = this.palette.cursor;
    ctx.fillStyle = this.palette.cursorDot;
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(center, this.top - 6);
    ctx.lineTo(center, this.bottom + 6);
    ctx.stroke();
    ctx.beginPath();
    ctx.arc(center, this.top - 6, 3, 0, 2 * Math.PI);
    ctx.fill();
    if (midi === undefined || midi < LOW_MIDI || midi > HIGH_MIDI ||
      midi < this.pitchCenter - this.pitchSpan / 2 || midi > this.pitchCenter + this.pitchSpan / 2) {
      return;
    }
    const y: number = this.y(midi);
    ctx.strokeStyle = this.palette.guideLine;
    ctx.beginPath();
    ctx.moveTo(LABEL_GUTTER, y);
    ctx.lineTo(ctx.width - LABEL_GUTTER, y);
    ctx.stroke();
  }
}
