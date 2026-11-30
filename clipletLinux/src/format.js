// Date filters, labels and small formatting helpers. Timestamps are epoch milliseconds.

/** The five date filters from linuxre.md, applied to `last_used_at`. */
export const DATE_FILTERS = [
  { id: "today", label: "Today" },
  { id: "yesterday", label: "Yesterday" },
  { id: "this_week", label: "This week" },
  { id: "last_week", label: "Last week" },
  { id: "last_30", label: "Last 30 days" },
];

export const KINDS = [
  { id: "text", label: "Text" },
  { id: "image", label: "Image" },
  { id: "color", label: "Color" },
  { id: "file", label: "File" },
  { id: "link", label: "Link" },
  { id: "unknown", label: "Unknown" },
];

/** Values accepted by `set_retention_days` (crates/core/src/retention.rs). 0 = never. */
export const RETENTION_OPTIONS = [
  { days: 7, label: "7 days" },
  { days: 15, label: "15 days" },
  { days: 30, label: "30 days" },
  { days: 0, label: "Never" },
];

export const BOARD_COLORS = [
  "#EF4444",
  "#F97316",
  "#EAB308",
  "#22C55E",
  "#14B8A6",
  "#3B82F6",
  "#8B5CF6",
  "#EC4899",
];

const PLATFORMS = { linux: "Linux", macos: "Mac", ios: "iPhone", ipados: "iPad" };

export function platformLabel(platform) {
  return PLATFORMS[platform] ?? platform;
}

function startOfDay(date) {
  const d = new Date(date);
  d.setHours(0, 0, 0, 0);
  return d;
}

// Calendar arithmetic (not 24 h steps), so days stay right across DST changes.
function addDays(date, days) {
  const d = new Date(date);
  d.setDate(d.getDate() + days);
  return d;
}

/**
 * `{ used_from, used_to }` for a date filter id, in local time; weeks start on Monday.
 * `used_to` is exclusive. Unknown id = no date filter.
 */
export function dateRange(id, now = new Date()) {
  const today = startOfDay(now);
  const monday = addDays(today, -((today.getDay() + 6) % 7));
  switch (id) {
    case "today":
      return { used_from: +today, used_to: null };
    case "yesterday":
      return { used_from: +addDays(today, -1), used_to: +today };
    case "this_week":
      return { used_from: +monday, used_to: null };
    case "last_week":
      return { used_from: +addDays(monday, -7), used_to: +monday };
    case "last_30":
      return { used_from: +addDays(today, -29), used_to: null };
    default:
      return { used_from: null, used_to: null };
  }
}

const timeFmt = new Intl.DateTimeFormat(undefined, { hour: "2-digit", minute: "2-digit" });
const weekdayFmt = new Intl.DateTimeFormat(undefined, { weekday: "long" });
const dateFmt = new Intl.DateTimeFormat(undefined, { day: "numeric", month: "short", year: "numeric" });
const fullFmt = new Intl.DateTimeFormat(undefined, { dateStyle: "full", timeStyle: "short" });

/** "Just now", "5 min ago", "Yesterday, 14:02", "Monday", "3 Nov 2026". */
export function relativeTime(ms, now = Date.now()) {
  const diff = now - ms;
  if (diff < 60_000) return "Just now";
  if (diff < 3_600_000) return `${Math.floor(diff / 60_000)} min ago`;
  const today = startOfDay(now);
  if (ms >= +today) return `${Math.floor(diff / 3_600_000)} h ago`;
  if (ms >= +addDays(today, -1)) return `Yesterday, ${timeFmt.format(ms)}`;
  if (ms >= +addDays(today, -6)) return weekdayFmt.format(ms);
  return dateFmt.format(ms);
}

export function fullDate(ms) {
  return fullFmt.format(ms);
}

export function formatBytes(bytes) {
  if (bytes < 1024) return `${bytes} B`;
  const units = ["KB", "MB", "GB"];
  let size = bytes / 1024;
  let unit = 0;
  while (size >= 1024 && unit < units.length - 1) {
    size /= 1024;
    unit += 1;
  }
  return `${size < 10 ? size.toFixed(1) : Math.round(size)} ${units[unit]}`;
}
