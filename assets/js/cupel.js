// The dashboard's only script: connect the LiveView socket with its hooks. Built by `mix assets.build`
// into priv/static/cupel.js together with phoenix and phoenix_live_view, so the host needs
// no bundler. The socket path comes from the layout's `phx-socket` attribute.
import { Socket } from "phoenix";
import { LiveSocket } from "phoenix_live_view";

const html = document.documentElement;
const socketPath = html.getAttribute("phx-socket") || "/live";
const csrfMeta = document.querySelector("meta[name='csrf-token']");
const csrfToken = csrfMeta ? csrfMeta.getAttribute("content") : null;

// CupelCopy (US-1.16): a button whose click copies its data-copy text to the clipboard,
// then reads data-copied, or data-copy-failed when the browser has no clipboard (outside a
// secure context navigator.clipboard is undefined) or refuses the write, for 2 s.
const CupelCopy = {
  mounted() {
    this.label = this.el.textContent;
    this.onClick = () => this.copy();
    this.el.addEventListener("click", this.onClick);
  },
  copy() {
    const text = this.el.dataset.copy || "";
    const clipboard = navigator.clipboard;
    if (!clipboard || typeof clipboard.writeText !== "function") {
      this.show(false);
      return;
    }
    let write;
    try {
      write = clipboard.writeText(text);
    } catch (_error) {
      this.show(false);
      return;
    }
    Promise.resolve(write).then(
      () => this.show(true),
      () => this.show(false)
    );
  },
  show(ok) {
    const text = ok ? this.el.dataset.copied : this.el.dataset.copyFailed;
    this.el.textContent = text || this.label;
    clearTimeout(this.timer);
    this.timer = setTimeout(() => {
      this.el.textContent = this.label;
    }, 2000);
  },
  destroyed() {
    clearTimeout(this.timer);
  },
};

const liveSocket = new LiveSocket(socketPath, Socket, {
  params: { _csrf_token: csrfToken },
  hooks: { CupelCopy },
});

// The trace detail screen dispatches this on the span panel when a span is selected, so
// at phone width, where the panel sits below the tree, it scrolls into view.
window.addEventListener("cupel:scroll-to", (event) => {
  event.target.scrollIntoView({ block: "nearest", behavior: "smooth" });
});

liveSocket.connect();
window.cupelLiveSocket = liveSocket;
