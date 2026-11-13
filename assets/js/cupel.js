// The dashboard's only script: connect the LiveView socket. Built by `mix assets.build`
// into priv/static/cupel.js together with phoenix and phoenix_live_view, so the host needs
// no bundler. The socket path comes from the layout's `phx-socket` attribute.
import { Socket } from "phoenix";
import { LiveSocket } from "phoenix_live_view";

const html = document.documentElement;
const socketPath = html.getAttribute("phx-socket") || "/live";
const csrfMeta = document.querySelector("meta[name='csrf-token']");
const csrfToken = csrfMeta ? csrfMeta.getAttribute("content") : null;

const liveSocket = new LiveSocket(socketPath, Socket, {
  params: { _csrf_token: csrfToken },
});

// The trace detail screen dispatches this on the span panel when a span is selected, so
// at phone width, where the panel sits below the tree, it scrolls into view.
window.addEventListener("cupel:scroll-to", (event) => {
  event.target.scrollIntoView({ block: "nearest", behavior: "smooth" });
});

liveSocket.connect();
window.cupelLiveSocket = liveSocket;
