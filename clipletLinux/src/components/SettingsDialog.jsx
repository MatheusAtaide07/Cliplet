import { useState } from "react";
import { RETENTION_OPTIONS } from "../format";
import { Icon } from "../icons";
import { getThemePref, setThemePref, THEMES } from "../theme";
import CloudKeyField from "./CloudKeyField";
import { CloudUrlField, SetupSql, SyncStatus } from "./CloudSync";
import Modal from "./Modal";

/**
 * Appearance, retention (linuxre.md, feature 7), the cloud sync (Supabase project URL, API key,
 * status) and the local database.
 */
export default function SettingsDialog({ retentionDays, onRetention, dbPath, notify, onClose }) {
  const [theme, setTheme] = useState(getThemePref);
  const chooseTheme = (id) => {
    setThemePref(id);
    setTheme(id);
  };

  return (
    <Modal
      title="Settings"
      onClose={onClose}
      width={500}
      focusField={false}
      footer={
        <>
          <span className="grow" />
          <button className="btn btn-blue" onClick={onClose}>
            Done
          </button>
        </>
      }
    >
      <section className="setting">
        <h3>Appearance</h3>
        <div className="segmented" role="radiogroup" aria-label="Appearance">
          {THEMES.map((t) => (
            <button
              key={t.id}
              role="radio"
              aria-checked={theme === t.id}
              className={theme === t.id ? "on" : ""}
              onClick={() => chooseTheme(t.id)}
            >
              {t.label}
            </button>
          ))}
        </div>
        <p className="hint">System follows the light or dark setting of your desktop.</p>
      </section>

      <section className="setting">
        <h3>Delete unused entries after</h3>
        <p className="hint">
          Entries you have not copied or opened for this long are removed, with their files.
        </p>
        <div className="segmented" role="radiogroup" aria-label="Delete unused entries after">
          {RETENTION_OPTIONS.map((o) => (
            <button
              key={o.days}
              role="radio"
              aria-checked={retentionDays === o.days}
              className={retentionDays === o.days ? "on" : ""}
              disabled={retentionDays === null}
              onClick={() => onRetention(o.days)}
            >
              {o.label}
            </button>
          ))}
        </div>
        <p className="hint">Entries in a board and entries sent to the cloud are always kept.</p>
      </section>

      <section className="setting">
        <h3>Cloud sync</h3>
        <p className="hint">
          Entries you send to the cloud sync with your other computers through your own Supabase
          project, with their boards. Nothing is uploaded unless you choose Send to cloud on an
          entry. Content is stored as is in your project, protected by its secret key and HTTPS.
        </p>
        <SyncStatus />
        <SetupSql />
        <CloudUrlField notify={notify} />
        <p className="hint">
          The secret key is kept in your system keyring (KWallet or GNOME Keyring), never in the
          Cliplet database. Without a keyring, you can save it in a file only you can read.
        </p>
        <CloudKeyField notify={notify} />
      </section>

      <section className="setting">
        <h3>Local database</h3>
        <p className="hint">
          Your history lives on this computer, in a database Cliplet created the first time it ran.
        </p>
        <div className="path">
          <Icon name="database" size={15} />
          <code>{dbPath}</code>
        </div>
      </section>
    </Modal>
  );
}
