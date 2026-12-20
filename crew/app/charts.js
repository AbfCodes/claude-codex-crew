import { colors, duration, finite, h, num, patch } from './lib.js';
import { empty, row, table } from './components.js';

const svg = (tag, props, ...children) => h(`svg:${tag}`, props, ...children);
const paint = (series, index) => `var(--${series.color ?? colors[index % colors.length]})`;
// A long silence means the computer was off, so the line stops instead of inventing values.
const silences = labels => {
  const gaps = labels.map((label, index) => index ? label.stamp - labels[index - 1].stamp : 0);
  const usual = [...gaps].sort((left, right) => left - right)[Math.floor(gaps.length / 2)];
  return gaps.map(gap => gap > Math.max(3600000, usual * 6));
};
const outline = (points, pointX, pointY, breaks) => {
  let previous = false;
  return points.map((value, index) => {
    const prefix = previous && !breaks[index] ? 'L' : 'M';
    previous = finite(value);
    return previous ? `${prefix}${pointX(index)} ${pointY(value)}` : '';
  }).join(' ');
};
const stackedEnd = (left, top, width, height) => {
  const radius = Math.min(4, height / 2, width / 2);
  const right = left + width;
  const bottom = top + height;
  return `M${left} ${bottom} V${top + radius} Q${left} ${top} ${left + radius} ${top} H${right - radius} Q${right} ${top} ${right} ${top + radius} V${bottom} Z`;
};

const timeSteps = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400].map(seconds => seconds * 1000);
function roundScale(value, format) {
  const target = value / 4;
  if (format === duration && target <= timeSteps.at(-1)) return 4 * timeSteps.find(step => step >= target);
  const power = 10 ** Math.floor(Math.log10(target));
  return 4 * Math.max(format === num ? 1 : 0, [1, 2, 5, 10].find(step => step * power >= target) * power);
}

class CrewChart extends HTMLElement {
  connectedCallback() {
    this.observer ??= new ResizeObserver(() => this.draw());
    this.observer.observe(this);
    this.updateChart(this.chartData);
  }

  disconnectedCallback() { this.observer?.disconnect(); }

  updateChart(data) {
    this.chartData = data;
    if (!data || data.signature === this.signature) return;
    this.signature = data.signature;
    this.draw();
  }

  draw() {
    if (!this.chartData || !this.isConnected) return;
    const width = Math.floor(this.clientWidth);
    if (width < 80 || (width === this.width && this.drawn === this.signature)) return;
    this.width = width;
    this.drawn = this.signature;
    const { labels, series, type, format, title, maximum, markers } = this.chartData;
    if (!labels.length || !series.some(item => item.values.some(finite) || item.notes?.some(Boolean))) {
      patch(this, [empty('No samples yet', 'This chart fills in as the crew records activity.')]);
      return;
    }
    const top = 12;
    const bottom = 146;
    const left = Math.min(63, width * .22);
    const direct = type === 'line' && series.length > 1 && series.length <= 4 && width >= 430 && series.every(item => item.label.length <= 16);
    const right = width - (direct ? 113 : 17);
    const step = (right - left) / labels.length;
    const scale = maximum ?? roundScale(Math.max(1, ...labels.map((label, index) => type === 'line'
      ? Math.max(...series.map(item => item.values[index] ?? 0))
      : series.reduce((sum, item) => sum + (item.values[index] ?? 0), 0))), format);
    const firstStamp = labels[0]?.stamp;
    const lastStamp = labels.at(-1)?.stamp;
    const timed = type === 'line' && finite(firstStamp) && finite(lastStamp) && lastStamp > firstStamp;
    const stampX = stamp => left + (right - left) * (stamp - firstStamp) / (lastStamp - firstStamp);
    const pointX = index => timed ? stampX(labels[index].stamp) : left + step * (index + .5);
    const pointY = value => bottom - (bottom - top) * Math.min(value / scale, 1);
    const axis = [0, .25, .5, .75, 1].map(fraction => {
      const ordinate = pointY(scale * fraction);
      return svg('g', {}, svg('line', { x1: left, x2: right, y1: ordinate, y2: ordinate, class: 'chart-grid' }),
        svg('text', { x: left - 5, y: ordinate + 4, 'text-anchor': 'end', class: 'chart-text' }, format(scale * fraction)));
    });
    const breaks = timed ? silences(labels) : [];
    const marks = type === 'line' ? series.map((item, index) => [svg('path', { d: outline(item.values, pointX, pointY, breaks), fill: 'none', stroke: paint(item, index), 'stroke-width': 2 }),
      item.values.filter(finite).length === 1 && item.values.map((value, point) => finite(value) && svg('circle', { cx: pointX(point), cy: pointY(value), r: 3, fill: paint(item, index) })),
      item.notes?.map((note, point) => note === 'Unreachable' && svg('path', { d: `M${pointX(point) - 2} ${bottom - 4}l4 4m0-4-4 4`, stroke: paint(item, index), 'stroke-width': 2 }))])
      : labels.map((label, index) => {
        let total = 0;
        const barWidth = Math.min(24, step * .65);
        const visible = series.map((item, seriesIndex) => ({ value: item.values[index], seriesIndex })).filter(item => finite(item.value) && item.value > 0);
        return visible.map(({ value, seriesIndex }, stackIndex) => {
          const base = pointY(total);
          total += value;
          const height = Math.max(.5, base - pointY(total) - (stackIndex ? 2 : 0));
          const edge = pointX(index) - barWidth / 2;
          return stackIndex === visible.length - 1
            ? svg('path', { d: stackedEnd(edge, pointY(total), barWidth, height), fill: paint(series[seriesIndex], seriesIndex) })
            : svg('rect', { x: edge, y: pointY(total), width: barWidth, height, rx: 4, fill: paint(series[seriesIndex], seriesIndex) });
        });
      });
    let lastTick = -Infinity;
    let lastText;
    const ticks = labels.map((label, index) => {
      const position = pointX(index);
      const shown = label.short ?? label.text;
      if (position - lastTick < 72 || (timed && shown === lastText)) return null;
      lastTick = position;
      lastText = shown;
      return svg('text', { x: Math.min(width - 37, position), y: 166, 'text-anchor': 'middle', class: 'chart-text' }, shown);
    });
    const directLabels = direct ? series.map(item => ({ label: item.label, index: item.values.findLastIndex(finite), item })).filter(item => item.index >= 0)
      .sort((first, second) => second.item.values[second.index] - first.item.values[first.index]) : [];
    let lastDirect = top - 14;
    const endpoints = directLabels.map(({ label, index, item }, position) => {
      const y = pointY(item.values[index]);
      const ordinate = Math.max(lastDirect + 14, Math.min(y, bottom - (directLabels.length - 1 - position) * 14));
      lastDirect = ordinate;
      return [svg('path', { d: `M${pointX(index)} ${y}L${right + 6} ${ordinate}`, fill: 'none', class: 'chart-grid' }),
        svg('text', { x: right + 9, y: ordinate + 4, class: 'chart-text' }, label)];
    });
    const nearestMarkers = new Map();
    const markerLines = timed ? markers.filter(marker => marker.stamp >= firstStamp && marker.stamp <= lastStamp).map(marker => {
      const nearest = labels.reduce((best, label, index) => Math.abs(label.stamp - marker.stamp) < Math.abs(labels[best].stamp - marker.stamp) ? index : best, 0);
      nearestMarkers.set(nearest, [...(nearestMarkers.get(nearest) ?? []), marker.label]);
      return svg('line', { x1: stampX(marker.stamp), x2: stampX(marker.stamp), y1: top, y2: bottom, class: 'chart-grid' }, svg('title', {}, marker.label));
    }) : [];
    const plot = h('div', { class: 'chart-plot', 'data-key': 'plot' });
    const crosshair = svg('line', { x1: 0, x2: 0, y1: top, y2: bottom, class: 'chart-crosshair', visibility: 'hidden', 'data-crosshair': '' });
    const tooltip = h('div', { class: 'chart-tooltip', 'data-tooltip': '' });
    tooltip.hidden = true;
    const read = index => [labels[index].text, ...series.map(item => `${item.label}: ${item.notes?.[index] ?? format(item.values[index])}`),
      ...(nearestMarkers.get(index) ?? []).map(label => `Task started near sample: ${label}`)].join('\n');
    function highlight(event, index, show) {
      const container = event.currentTarget.closest('.chart-plot');
      const tip = container.querySelector('[data-tooltip]');
      const line = container.querySelector('[data-crosshair]');
      tip.hidden = !show;
      line.setAttribute('visibility', show && type === 'line' ? 'visible' : 'hidden');
      if (!show) return;
      tip.textContent = read(index);
      tip.style.left = `${Math.max(0, Math.min(pointX(index) + 8, width - tip.offsetWidth))}px`;
      line.setAttribute('x1', pointX(index));
      line.setAttribute('x2', pointX(index));
    }
    plot.append(svg('svg', { width, height: 174, role: 'group', 'aria-label': title }, axis, markerLines, marks, ticks, endpoints, crosshair,
      labels.map((label, index) => {
        const start = index ? (pointX(index - 1) + pointX(index)) / 2 : left;
        const end = index + 1 < labels.length ? (pointX(index) + pointX(index + 1)) / 2 : right;
        return svg('rect', { 'data-key': `point-${label.stamp ?? index}`, x: start, y: top, width: Math.max(1, end - start), height: bottom - top,
          fill: 'transparent', tabindex: '0', 'aria-label': read(index), onpointerenter: event => highlight(event, index, true),
          onpointerleave: event => highlight(event, index, event.currentTarget === document.activeElement), onfocus: event => highlight(event, index, true), onblur: event => highlight(event, index, false) });
      })), tooltip);
    const legend = series.length > 1 && h('div', { class: 'chart-legend' }, series.map((item, index) => h('span', {},
      h('span', { class: 'swatch', 'aria-hidden': 'true' }, svg('svg', { width: 9, height: 9 }, svg('rect', { width: 9, height: 9, rx: 2, fill: paint(item, index) }))), item.label)));
    patch(this, [plot, ...(legend ? [legend] : []), h('details', { 'data-key': 'table' }, h('summary', {}, 'Show as table'),
      table(['Sample', ...series.map(item => item.label)], labels.map((label, index) => row(index, [label.text, ...series.map(item => item.notes?.[index] ?? format(item.values[index]))])), title))]);
  }
}
customElements.define('crew-chart', CrewChart);

export function chart(title, labels, series, { type = 'bar', format = num, maximum, markers = [] } = {}) {
  const node = h('crew-chart');
  node.chartData = { title, labels: labels.map(label => typeof label === 'string' ? { text: label } : label), series, type, format, maximum, markers,
    signature: JSON.stringify([title, labels, series, type, maximum, markers]) };
  return node;
}

export function miniChart(samples) {
  if (!samples.length) return h('span', { class: 'muted' }, 'No recent totals');
  const max = Math.max(1, ...samples.map(sample => (sample.done ?? 0) + (sample.failed ?? 0)));
  return svg('svg', { class: 'mini-chart', width: 120, height: 24, viewBox: '0 0 120 24', role: 'img', 'aria-label': 'Finished and failed tasks over seven days' },
    samples.map((sample, index) => {
      const done = (sample.done ?? 0) / max * 20;
      const failed = (sample.failed ?? 0) / max * 20;
      const x = 3 + index * 16;
      return svg('g', {}, svg('title', {}, `${sample.day ?? 'Day'}: ${num(sample.done ?? 0)} finished, ${num(sample.failed ?? 0)} failed`),
        svg('rect', { x, y: 22 - done, width: 10, height: Math.max(done, 1), rx: 2, fill: done ? 'var(--blue)' : 'var(--line)' }),
        failed > 0 && svg('rect', { x, y: 22 - done - failed, width: 10, height: Math.max(1, failed - (done ? 2 : 0)), rx: 2, fill: 'var(--critical)' }));
    }));
}
