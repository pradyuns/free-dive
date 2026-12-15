// Shared OS-agnostic desktop ink renderer (`WKWebView` on macOS, `WebView2` on Windows).
//
// Security invariants:
// 1. Executed under `Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'`.
// 2. `innerHTML` / `outerHTML` / `insertAdjacentHTML` are NEVER used. Every vector shape and
//    label is built via `createElementNS` / `createElement` + validated numbers + `textContent`.
// 3. Trusted host controls (Orb & Native Physical Confirmation Panel) live in separate native
//    AppKit/Win32 panels outside this untrusted model ink canvas.

const SVG_NS = "http://www.w3.org/2000/svg";
const PALETTE = {
  white: "#f8fafc",
  red: "#f87171",
  amber: "#fbbf24",
  green: "#4ade80",
  cyan: "#38bdf8",
  blue: "#60a5fa",
};

const inkLayer = document.getElementById("ink-layer");
const checklistLayer = document.getElementById("checklist-layer");
const scoreboardLayer = document.getElementById("scoreboard-layer");
const ttlTimers = new Map();

// Each monitor gets its own click-through panel; global top-left coordinates are translated
// into panel-local CSS pixels by subtracting this display's top-left global origin.
let displayOrigin = { x: 0, y: 0 };

export function setDisplayOrigin(x, y) {
  displayOrigin = { x: finiteNumber(x, 0), y: finiteNumber(y, 0) };
}

function localX(globalX) {
  return finiteNumber(globalX) - displayOrigin.x;
}

function localY(globalY) {
  return finiteNumber(globalY) - displayOrigin.y;
}

function resolveColor(name) {
  return PALETTE[name] || PALETTE.white;
}

function finiteNumber(v, fallback = 0) {
  return typeof v === "number" && Number.isFinite(v) ? v : fallback;
}

function scheduleTtl(domId, ttlMs) {
  const existing = ttlTimers.get(domId);
  if (existing) {
    clearTimeout(existing);
    ttlTimers.delete(domId);
  }
  if (typeof ttlMs === "number" && Number.isFinite(ttlMs) && ttlMs > 0) {
    const timer = setTimeout(() => {
      const node = document.getElementById(domId);
      if (node) node.remove();
      ttlTimers.delete(domId);
    }, Math.min(ttlMs, 60000));
    ttlTimers.set(domId, timer);
  }
}

function buildSvgShape(shape) {
  const stroke = resolveColor(shape.color);
  const width = Math.min(Math.max(finiteNumber(shape.stroke_width, 2), 1), 12);

  switch (shape.kind) {
    case "line":
    case "arrow": {
      const line = document.createElementNS(SVG_NS, "line");
      line.setAttribute("x1", String(finiteNumber(shape.from?.x)));
      line.setAttribute("y1", String(finiteNumber(shape.from?.y)));
      line.setAttribute("x2", String(finiteNumber(shape.to?.x)));
      line.setAttribute("y2", String(finiteNumber(shape.to?.y)));
      line.setAttribute("stroke", stroke);
      line.setAttribute("stroke-width", String(width));
      line.setAttribute("stroke-linecap", "round");
      if (shape.kind === "line") return line;
      const group = document.createElementNS(SVG_NS, "g");
      const head = document.createElementNS(SVG_NS, "path");
      const x = finiteNumber(shape.to?.x);
      const y = finiteNumber(shape.to?.y);
      const angle = Math.atan2(y - finiteNumber(shape.from?.y), x - finiteNumber(shape.from?.x));
      const size = Math.max(6, width * 3);
      head.setAttribute("d", `M0 0 L${-size} ${size / 2} L${-size} ${-size / 2} Z`);
      head.setAttribute("transform", `translate(${x} ${y}) rotate(${angle * 180 / Math.PI})`);
      head.setAttribute("fill", stroke);
      group.appendChild(line);
      group.appendChild(head);
      return group;
    }
    case "rect": {
      const rect = document.createElementNS(SVG_NS, "rect");
      rect.setAttribute("x", String(finiteNumber(shape.bounds?.x)));
      rect.setAttribute("y", String(finiteNumber(shape.bounds?.y)));
      rect.setAttribute("width", String(Math.max(0, finiteNumber(shape.bounds?.width))));
      rect.setAttribute("height", String(Math.max(0, finiteNumber(shape.bounds?.height))));
      rect.setAttribute("fill", "none");
      rect.setAttribute("stroke", stroke);
      rect.setAttribute("stroke-width", String(width));
      return rect;
    }
    case "circle": {
      const circle = document.createElementNS(SVG_NS, "circle");
      circle.setAttribute("cx", String(finiteNumber(shape.center?.x)));
      circle.setAttribute("cy", String(finiteNumber(shape.center?.y)));
      circle.setAttribute("r", String(Math.max(0, finiteNumber(shape.radius))));
      circle.setAttribute("fill", "none");
      circle.setAttribute("stroke", stroke);
      circle.setAttribute("stroke-width", String(width));
      return circle;
    }
    case "polyline": {
      if (!Array.isArray(shape.points) || shape.points.length === 0) return null;
      const poly = document.createElementNS(SVG_NS, "polyline");
      const pts = shape.points
        .slice(0, 256)
        .map((p) => `${finiteNumber(p.x)},${finiteNumber(p.y)}`)
        .join(" ");
      poly.setAttribute("points", pts);
      poly.setAttribute("fill", "none");
      poly.setAttribute("stroke", stroke);
      poly.setAttribute("stroke-width", String(width));
      poly.setAttribute("stroke-linejoin", "round");
      return poly;
    }
    case "label": {
      const text = document.createElementNS(SVG_NS, "text");
      text.setAttribute("x", String(finiteNumber(shape.at?.x)));
      text.setAttribute("y", String(finiteNumber(shape.at?.y)));
      text.setAttribute("fill", stroke);
      const size = Math.min(Math.max(finiteNumber(shape.font_size_px, 14), 11), 64);
      text.setAttribute("font-size", String(size));
      text.textContent = String(shape.text ?? "").slice(0, 240);
      return text;
    }
    default:
      return null;
  }
}

// Keep model nodes in a disjoint namespace, even for an id such as "layer".
function validId(id) {
  return typeof id === "string" && /^[A-Za-z0-9_-]{1,64}$/.test(id);
}

export function dispatchInkCommand(cmd) {
  if (cmd.op === "clear_ink") {
    if (cmd.target_id != null && !validId(cmd.target_id)) return;
  } else if (cmd.op === "update_checklist_item") {
    if (!validId(cmd.checklist_id) || !validId(cmd.item_id)) return;
  } else if (!validId(cmd.id)) {
    return;
  }
  switch (cmd.op) {
    case "draw_text": {
      const domId = `model-ink-${cmd.id}`;
      let el = document.getElementById(domId);
      if (!el) {
        el = document.createElement("div");
        el.id = domId;
        el.className = "floating-note";
        inkLayer.appendChild(el);
      }
      el.style.left = `${localX(cmd.position?.x)}px`;
      el.style.top = `${localY(cmd.position?.y)}px`;
      el.style.color = resolveColor(cmd.color);
      const size = Math.min(Math.max(finiteNumber(cmd.font_size_px, 16), 11), 64);
      el.style.fontSize = `${size}px`;
      el.textContent = String(cmd.text ?? "").slice(0, 240);
      scheduleTtl(domId, cmd.ttl_ms);
      break;
    }
    case "draw_vector": {
      const domId = `model-ink-${cmd.id}`;
      let container = document.getElementById(domId);
      if (!container) {
        container = document.createElement("div");
        container.id = domId;
        container.className = "svg-annotation";
        inkLayer.appendChild(container);
      }
      const w = Math.max(1, finiteNumber(cmd.bounds?.width, 1));
      const h = Math.max(1, finiteNumber(cmd.bounds?.height, 1));
      container.style.left = `${localX(cmd.bounds?.x)}px`;
      container.style.top = `${localY(cmd.bounds?.y)}px`;
      container.style.width = `${w}px`;
      container.style.height = `${h}px`;

      const svg = document.createElementNS(SVG_NS, "svg");
      svg.setAttribute("width", String(w));
      svg.setAttribute("height", String(h));
      // Shapes stay in global points. Only the outer box is display-local.
      svg.setAttribute("viewBox", `${finiteNumber(cmd.bounds?.x)} ${finiteNumber(cmd.bounds?.y)} ${w} ${h}`);

      const shapes = Array.isArray(cmd.shapes) ? cmd.shapes.slice(0, 64) : [];
      for (const shape of shapes) {
        const node = buildSvgShape(shape);
        if (node) svg.appendChild(node);
      }
      container.replaceChildren(svg);
      scheduleTtl(domId, cmd.ttl_ms);
      break;
    }
    case "pin_checklist": {
      const domId = `model-ink-${cmd.id}`;
      let card = document.getElementById(domId);
      if (!card) {
        card = document.createElement("div");
        card.id = domId;
        card.className = "checklist-card";
        checklistLayer.appendChild(card);
      }
      card.style.left = `${localX(cmd.anchor?.x)}px`;
      card.style.top = `${localY(cmd.anchor?.y)}px`;

      const children = [];
      const title = document.createElement("strong");
      title.textContent = String(cmd.title ?? "").slice(0, 120);
      children.push(title);

      const items = Array.isArray(cmd.items) ? cmd.items.slice(0, 20) : [];
      for (const item of items) {
        if (!validId(item.id)) continue;
        const row = document.createElement("div");
        row.id = `model-row:${cmd.id}:${item.id}`;
        row.dataset.label = String(item.label ?? "").slice(0, 140);
        row.textContent = `${item.checked ? "[x]" : "[ ]"} ${row.dataset.label}`;
        children.push(row);
      }
      card.replaceChildren(...children);
      break;
    }
    case "update_checklist_item": {
      const row = document.getElementById(`model-row:${cmd.checklist_id}:${cmd.item_id}`);
      if (row) {
        const label = row.dataset.label || "";
        row.textContent = `${cmd.checked ? "[x]" : "[ ]"} ${label}`;
      }
      break;
    }
    case "update_scoreboard": {
      const domId = `model-ink-${cmd.id}`;
      let board = document.getElementById(domId);
      if (!board) {
        board = document.createElement("div");
        board.id = domId;
        board.className = "score-badge";
        board.style.top = "16px";
        board.style.right = "16px";
        scoreboardLayer.appendChild(board);
      }
      const entries = Array.isArray(cmd.entries) ? cmd.entries.slice(0, 8) : [];
      const rows = entries.map((entry) => {
        const row = document.createElement("div");
        row.textContent = `${String(entry.label ?? "").slice(0, 48)}: ${finiteNumber(entry.score, 0)}`;
        return row;
      });
      board.replaceChildren(...rows);
      break;
    }
    case "clear_ink": {
      if (cmd.target_id) {
        const domId = `model-ink-${cmd.target_id}`;
        const el = document.getElementById(domId);
        if (el) el.remove();
        scheduleTtl(domId, 0);
      } else {
        inkLayer.replaceChildren();
        checklistLayer.replaceChildren();
        scoreboardLayer.replaceChildren();
        for (const timer of ttlTimers.values()) clearTimeout(timer);
        ttlTimers.clear();
      }
      break;
    }
  }
}

window.freeDiveDispatch = dispatchInkCommand;
window.freeDiveSetDisplayOrigin = setDisplayOrigin;
