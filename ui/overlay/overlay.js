// Shared OS-agnostic desktop ink renderer (`WKWebView` on macOS, `WebView2` on Windows).
// Dispatched via `window.freeDiveDispatch(overlayCommand)`.

const orbPill = document.getElementById("orb-pill");
const orbCaption = document.getElementById("orb-caption");
const inkLayer = document.getElementById("ink-layer");
const checklistLayer = document.getElementById("checklist-layer");
const scoreboardLayer = document.getElementById("scoreboard-layer");

export function dispatchOverlayCommand(cmd) {
  switch (cmd.op) {
    case "set_orb_state": {
      orbPill.dataset.state = cmd.state;
      orbCaption.textContent = cmd.caption || "free-dive";
      break;
    }
    case "draw_text": {
      let el = document.getElementById(`text-${cmd.id}`);
      if (!el) {
        el = document.createElement("div");
        el.id = `text-${cmd.id}`;
        el.className = "floating-note";
        inkLayer.appendChild(el);
      }
      el.style.left = `${cmd.position.x}px`;
      el.style.top = `${cmd.position.y}px`;
      el.textContent = cmd.text;
      break;
    }
    case "draw_svg": {
      let el = document.getElementById(`svg-${cmd.id}`);
      if (!el) {
        el = document.createElement("div");
        el.id = `svg-${cmd.id}`;
        el.className = "svg-annotation";
        inkLayer.appendChild(el);
      }
      el.style.left = `${cmd.bounds.x}px`;
      el.style.top = `${cmd.bounds.y}px`;
      el.style.width = `${cmd.bounds.width}px`;
      el.style.height = `${cmd.bounds.height}px`;
      el.innerHTML = cmd.svg_markup;
      break;
    }
    case "pin_checklist": {
      let card = document.getElementById(`checklist-${cmd.id}`);
      if (!card) {
        card = document.createElement("div");
        card.id = `checklist-${cmd.id}`;
        card.className = "checklist-card";
        checklistLayer.appendChild(card);
      }
      card.style.left = `${cmd.anchor.x}px`;
      card.style.top = `${cmd.anchor.y}px`;
      card.innerHTML = "";
      const title = document.createElement("strong");
      title.textContent = cmd.title;
      card.appendChild(title);
      for (const item of cmd.items) {
        const row = document.createElement("div");
        row.id = `check-${cmd.id}-${item.id}`;
        row.textContent = `${item.checked ? "[x]" : "[ ]"} ${item.label}`;
        card.appendChild(row);
      }
      break;
    }
    case "clear_overlay": {
      inkLayer.innerHTML = "";
      checklistLayer.innerHTML = "";
      scoreboardLayer.innerHTML = "";
      break;
    }
  }
}

window.freeDiveDispatch = dispatchOverlayCommand;
