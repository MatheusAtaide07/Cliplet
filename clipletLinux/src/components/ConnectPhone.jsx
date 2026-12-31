import { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { api } from "../api";
import { Icon } from "../icons";
import Modal from "./Modal";

const SHOWN_MS = 60_000;
const BORDER = 4; // squares of white that a scanner needs around the code

/**
 * Shows a QR code that Cliplet on an iPhone scans to connect to the same project, like the Mac
 * app's. The code holds the secret key: it takes the user's password, and goes away by itself.
 */
export default function ConnectPhone() {
  const [code, setCode] = useState(null); // { size, path } while shown
  const [asking, setAsking] = useState(false);
  const [error, setError] = useState("");
  const [reachable, setReachable] = useState(false);

  useEffect(() => {
    // A Supabase on this computer: a phone can't reach it.
    api.getCloudUrl().then((url) => setReachable(Boolean(url) && !url.startsWith("http://")), () => {});
  }, []);

  // Not left behind for the next time the panel opens.
  useEffect(() => api.onPanelToggle((visible) => !visible && setCode(null)), []);

  if (!reachable) return null;

  const show = async () => {
    setAsking(true);
    setError("");
    try {
      setCode(await api.connectPhone());
    } catch (e) {
      setError(String(e));
    } finally {
      setAsking(false);
    }
  };

  return (
    <div className="connect-phone">
      <button className="btn btn-ghost" onClick={show} disabled={asking}>
        <Icon name="qr" size={16} />
        Connect a phone...
      </button>
      {error && (
        <p className="form-error" role="alert">
          {error}
        </p>
      )}
      <p className="hint">
        Asks for your password, then shows a code for Cliplet on your iPhone to scan. It holds this
        project's secret key: anyone who scans or photographs it can read and delete everything in
        the project.
      </p>
      {code &&
        createPortal(
          <CodeDialog code={code} onClose={() => setCode(null)} />,
          document.querySelector(".panel"),
        )}
    </div>
  );
}

function CodeDialog({ code, onClose }) {
  const [end] = useState(() => Date.now() + SHOWN_MS);
  const [left, setLeft] = useState(SHOWN_MS);

  useEffect(() => {
    const timer = setInterval(() => setLeft(end - Date.now()), 250);
    return () => clearInterval(timer);
  }, [end]);

  const over = left <= 0;
  useEffect(() => {
    if (over) onClose();
  }, [over, onClose]);

  const seconds = Math.max(0, Math.ceil(left / 1000));
  const side = code.size + 2 * BORDER;
  return (
    <Modal
      title="Connect a phone"
      onClose={onClose}
      width={360}
      footer={
        <>
          <span className="muted code-timer">
            Goes away in {Math.floor(seconds / 60)}:{String(seconds % 60).padStart(2, "0")}
          </span>
          <span className="grow" />
          <button className="btn btn-blue" onClick={onClose}>
            Done
          </button>
        </>
      }
    >
      <div className="phone-code">
        <p>
          In Cliplet on your iPhone, open <b>Cloud sync</b> and tap <b>Scan code</b>.
        </p>
        <svg
          viewBox={`${-BORDER} ${-BORDER} ${side} ${side}`}
          shapeRendering="crispEdges"
          role="img"
          aria-label="QR code that connects a phone"
        >
          <path d={code.path} />
        </svg>
        <p className="code-warning">
          <Icon name="alert" size={16} />
          Don't share it or take a picture of it.
        </p>
      </div>
    </Modal>
  );
}
