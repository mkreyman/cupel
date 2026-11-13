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

liveSocket.connect();
window.cupelLiveSocket = liveSocket;
