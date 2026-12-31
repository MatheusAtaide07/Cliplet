import { useState } from "react";
import { api } from "../api";
import { RETENTION_OPTIONS } from "../format";
import { Icon } from "../icons";
import { getThemePref, setThemePref, THEMES } from "../theme";
import CloudKeyField from "./CloudKeyField";
import { CloudUrlField, SetupSql, SyncStatus } from "./CloudSync";
import CollapsibleSetting from "./CollapsibleSetting";
import ConnectPhone from "./ConnectPhone";
import HotkeySetting from "./HotkeySetting";
import Modal from "./Modal";
import StartupSetting from "./StartupSetting";

const TABS = [
  { id: "general", label: "General" },
  { id: "data", label: "Data & cloud" },
];

/**
 * General: appearance, opening at startup and the global shortcut. Data & cloud: retention
 * (linuxre.md, feature 7), the local database and the cloud sync (Supabase project URL, API key,
 * status).
 */
export default function SettingsDialog({ retentionDays, onRetention, dbPath, notify, onClose }) {
  const [tab, setTab] = useState("general");
  // Data & cloud asks the keyring for the key, which may prompt to unlock it: only when opened.
  // After that it stays mounted, so switching tabs keeps what was typed.
  const [dataOpened, setDataOpened] = useState(false);
  const openTab = (id) => {
    setTab(id);
    if (id === "data") setDataOpened(true);
  };

  const [connected, setConnected] = useState(false); // to a Supabase project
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
          <button className="btn btn-ghost" onClick={() => api.quit()}>
            Quit Cliplet
          </button>
          <span className="grow" />
          <button className="btn btn-blue" onClick={onClose}>
            Done
          </button>
        </>
      }
    >
      <div className="tabs" role="tablist">
        {TABS.map((t) => (
          <button
            key={t.id}
            role="tab"
            id={`tab-${t.id}`}
            aria-selected={tab === t.id}
            aria-controls={`settings-${t.id}`}
            className={tab === t.id ? "on" : ""}
            onClick={() => openTab(t.id)}
          >
            {t.label}
          </button>
        ))}
      </div>

      <div role="tabpanel" id="settings-general" aria-labelledby="tab-general" hidden={tab !== "general"}>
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

        <StartupSetting notify={notify} />
        <HotkeySetting notify={notify} />
      </div>

      {dataOpened && (
        <div role="tabpanel" id="settings-data" aria-labelledby="tab-data" hidden={tab !== "data"}>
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
            <h3>Local database</h3>
            <p className="hint">
              Your history lives on this computer, in a database Cliplet created the first time it ran.
            </p>
            <div className="path">
              <Icon name="database" size={15} />
              <code>{dbPath}</code>
            </div>
          </section>

          <CollapsibleSetting id="cloud" title="Cloud sync">
            <p className="hint">
              Entries you send to the cloud sync with your other computers through your own Supabase
              project, with their boards. Nothing is uploaded unless you choose Send to cloud on an
              entry. Content is stored as is in your project, protected by its secret key and HTTPS.
            </p>
            <SyncStatus onConnected={setConnected} />
            <SetupSql />
            <CloudUrlField notify={notify} />
            <p className="hint">
              The secret key is kept in your system keyring (KWallet or GNOME Keyring), never in the
              Cliplet database. Without a keyring, you can save it in a file only you can read.
            </p>
            <CloudKeyField notify={notify} />
            {connected && <ConnectPhone />}
          </CollapsibleSetting>
        </div>
      )}
    </Modal>
  );
}
