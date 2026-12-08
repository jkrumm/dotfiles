// The popup behind jk-status. props().kind:
//   "machine" — CPU and memory history (jk-status's samples, last 15 min) and the
//               top processes on that machine, refreshed every 3 s;
//   "usage"   — every Claude account: 5-hour and 7-day %, when each window resets.
import { View, div } from "gpui-kit";
import { v_flex, h_flex } from "gpui-base";
import { props as rawProps, theme, exec, shared, setShared, openOverlay, closeOverlay } from "herdr";

// An account's mode as one mark beside its numbers, from `claude-account status --json` (docs/claude-accounts.md
// §Displays; the one definition of modes and forecasts is claude-account's, this only maps them to glyphs): drain ↓,
// reserve ◆, paused ‖; normal, an override past its end and any other kind show none. Same map as scripts/statusline.sh
// and the heartbeat's quota row.
const MODE_MARK = { drain: "↓", reserve: "◆", paused: "‖" };
export const modeMark = (a) => (a?.mode && !a.mode.expired ? (MODE_MARK[a.mode.kind] ?? "") : "");

// A usage sample's staleness: `freshness` from claude-account usage --json (fresh, aging, stale, or none without a sample).
export const isStale = (a) => a?.freshness === "stale" || a?.freshness === "none";

// The sample's age from its `sampled_at` (epoch seconds), as "12m", "3h" or "2d"; '' without a sample.
export function ageWord(sampledAt, nowS = Date.now() / 1000) {
  if (sampledAt == null) return "";
  const s = Math.max(0, nowS - sampledAt);
  if (s < 3600) return `${Math.floor(s / 60)}m`;
  if (s < 48 * 3600) return `${Math.floor(s / 3600)}h`;
  return `${Math.floor(s / 86400)}d`;
}

// The forecast in words, only for an account that will not be full at its reset (status: no `full_at`, some of the week
// unused). Null otherwise, or when status gave no forecast.
export function forecastWords(a) {
  const f = a?.forecast;
  if (!f || f.full_at != null || !(f.waste_percent > 0) || f.weekly_at_reset == null) return null;
  return `ends the week at ${Math.round(f.weekly_at_reset)}%, ${Math.round(f.waste_percent)}% unused at reset`;
}
// What the mode is, in words ("drain until reset", "reserve for fable").
export const modeWords = (a) => {
  const m = a?.mode;
  if (!m || m.expired || !MODE_MARK[m.kind]) return null;
  return [m.kind, m.for ? `for ${m.for}` : null, m.until === "reset" ? "until reset" : null].filter(Boolean).join(" ");
};

// Same as jk-status' popupSpec (mods can't import each other; keep the two in step).
function popupSpec(props, height) {
  const { anchor, width } = props;
  return { mod: "jk-details", kind: "popup", frame: "none", width, height,
    at: { x: Math.max(8, Math.round(anchor.x - width / 2)), y: Math.max(8, Math.round(anchor.y - height - 10)) },
    props: { ...props, height } };
}

// pcpu, rss (KiB), full command; sorted by CPU, header dropped.
const TOP_ROWS = 10;
const TOP = `LC_ALL=C ps -Ao pcpu=,rss=,comm= -r | head -${TOP_ROWS}`;
const TOP_MS = 3000;
const BARS = 90;
const props = () => rawProps() ?? {};
// Anthropic renamed the tiers on 2026-10-30: Max 5x is "Max", Max 20x is "Ultra".
const PLAN = { max: "Max", ultra: "Ultra", max5x: "Max", max20x: "Ultra" };

const mem = (kib) => (kib >= 1048576 ? `${Math.round(kib / 1048576)}G` : `${Math.round(kib / 1024)}M`);
const name = (cmd) => cmd.replace(/\.app\/.*$/, ".app").split("/").pop();

function until(epoch) {
  if (!epoch) return ["—", ""];
  const s = epoch - Date.now() / 1000;
  if (s <= 0) return ["now", ""];
  const d = Math.floor(s / 86400), h = Math.floor((s % 86400) / 3600), m = Math.floor((s % 3600) / 60);
  // Formatted by hand: this runtime's toLocaleString ignores its options.
  const at = new Date(epoch * 1000);
  const hm = `${String(at.getHours()).padStart(2, "0")}:${String(at.getMinutes()).padStart(2, "0")}`;
  const clock = d >= 1 ? `${["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][at.getDay()]} ${hm}` : hm;
  return [`${d ? `${d}d ` : ""}${h}h ${m}m`, clock];
}

export default class JkDetails extends View {
  init(_props, cx) {
    this.top = null;
    if (props().kind === "usage") return;
    cx.timer.every(TOP_MS, (cx) => this.refresh(cx));
    this.refresh(cx);
  }

  refresh(cx) {
    cx.spawn(async (cx) => {
      const r = await exec("sh", ["-c", TOP], { on: props().machine ?? null }).catch(() => null);
      this.top = (r?.stdout ?? "").split("\n").map((l) => l.trim().match(/^([\d.]+)\s+(\d+)\s+(.+)$/)).filter(Boolean)
        .map(([, cpu, rss, cmd]) => ({ cpu: Number(cpu), rss: Number(rss), name: name(cmd) }));
      cx.notify();
    });
  }

  spark(t, label, values, unit, color) {
    const last = values.at(-1) ?? 0;
    const avg = values.length ? values.reduce((a, b) => a + b, 0) / values.length : 0;
    const max = values.length ? Math.max(...values) : 0;
    const bars = values.slice(-BARS);
    return v_flex().gap(4)
      .child(h_flex().gap(10).text_size(11.5).text_color(t.muted)
        .child(div().w(36).text_color(t.foreground).child(label))
        .child(div().child(`now ${Math.round(last)}${unit}`))
        .child(div().child(`avg ${Math.round(avg)}${unit}`))
        .child(div().child(`max ${Math.round(max)}${unit}`)))
      .child(h_flex().h(40).items_end().gap(1).p(2).rounded(4).bg(t.canvas)
        .children(bars.map((v, i) => div().id(`${label}-${i}`).w(3).flex_none().h(Math.max(1, (Math.min(v, 100) / 100) * 36)).bg(v >= 85 ? t.blocked : color))));
  }

  machine(t) {
    const m = props().machine ?? null;
    const hist = (shared("jk.history") ?? {})[m ?? ""] ?? [];
    // What the bar's chip leaves out: RAM in GiB, and (the mini) the load against the factory's admission ceiling.
    const last = hist.at(-1);
    const g = shared("jk.factory.glance");
    const load = m === "mini" && g && !g.empty && !g.stale ? (g.items ?? []).find((i) => i.key === "load") : null;
    const facts = [last?.total ? `RAM ${last.used.toFixed(1)} of ${last.total} GiB` : null, load?.value ? `load ${load.value} of the admission ceiling` : null].filter(Boolean);
    return v_flex().gap(12)
      .child(h_flex().gap(10).items_baseline()
        .child(div().text_size(13).font_bold().text_color(t.foreground).child(m ?? "MacBook"))
        .child(div().text_size(11.5).text_color(t.muted).child(facts.join(" · "))))
      .child(this.spark(t, "CPU", hist.map((s) => s.cpu), "%", t.accent))
      .child(this.spark(t, "MEM", hist.map((s) => s.mem), "%", t.ansi5))
      .child(div().text_size(10.5).text_color(t.dim).child(`${hist.length} samples · 5 s apart · newest right`))
      .child(v_flex().gap(2).text_size(11.5)
        .child(h_flex().gap(8).text_color(t.dim).child(div().w(48).text_right().child("CPU")).child(div().w(52).text_right().child("MEM")).child(div().child("process")))
        .children(Array.from({ length: TOP_ROWS }, (_, i) => this.top?.[i] ?? null).map((p, i) => !p ? h_flex().id(`p-${i}`).h(18).child(div().w(48).text_right().text_color(t.dim).child(i === 0 && this.top === null ? "…" : "")) : h_flex().id(`p-${i}`).h(18).gap(8)
          .child(div().w(48).text_right().text_color(p.cpu >= 50 ? t.blocked : t.foreground).child(`${Math.round(p.cpu)}%`))
          .child(div().w(52).text_right().text_color(t.muted).child(mem(p.rss)))
          .child(div().flex_1().truncate().text_color(t.muted).child(p.name)))));
  }

  // A health row's fix, as claude-account built it ("claude-relogin <id> --machine <m>"):
  // the wired re-login (docs/claude-accounts.md §Re-login), started detached. Anything
  // else is shown, never run.
  fix(row, cx) {
    if (!/^claude-relogin [\w.-]+ --machine (macbook|mini)$/.test(row.fix ?? "")) return;
    // jk-status watches this: it re-polls health ~60 s after the start and every minute until the row is gone.
    setShared("jk.relogin", { at: Date.now(), key: `${row.id}/${row.machine}/${row.check}` });
    exec("sh", ["-c", `PATH="$HOME/.local/bin:/opt/homebrew/bin:$HOME/.bun/bin:$PATH" nohup ${row.fix} >/dev/null 2>&1 &`]).catch(() => null);
    cx.notify();
  }

  issues(t, id) {
    const rows = (shared("jk.health") ?? []).filter((x) => x.id === id);
    return rows.map((x, i) => {
      const key = `${x.id}/${x.machine}/${x.check}`;
      const runnable = /^claude-relogin [\w.-]+ --machine (macbook|mini)$/.test(x.fix ?? "");
      return h_flex().id(`issue-${key}-${i}`).gap(8).items_center().text_size(11.5)
        .child(div().w(34).flex_none().text_color(t.dim).child(x.check))
        .child(div().flex_1().min_w(0).truncate().text_color(x.state === "fail" ? t.blocked : t.ansi3)
          .child(`${x.machine === "macbook" ? "MacBook" : x.machine}: ${x.detail}`))
        .when(runnable, (el) => el.child(shared("jk.relogin")?.key === key
          ? div().flex_none().text_color(t.dim).child("approve in browser")
          : div().id(`fix-${key}`).flex_none().px(6).rounded(4).bg(t.accent).text_color(t.accent_foreground).cursor_pointer()
              .on_click((_e, cx) => this.fix(x, cx)).child("Re-login")));
    });
  }

  usage(t) {
    const { accounts = [], pool = null } = shared("jk.usage") ?? {};
    // Fixed columns: label, %, countdown, clock — every reset lines up.
    const row = (label, value, resets) => {
      const [left, clock] = until(resets);
      return h_flex().gap(8).text_size(11.5)
        .child(div().w(34).flex_none().text_color(t.dim).child(label))
        .child(div().w(40).flex_none().text_right().text_color(value >= 90 ? t.blocked : t.foreground).child(value == null ? "?" : `${value}%`))
        .child(div().w(88).flex_none().text_right().text_color(t.muted).child(left))
        .child(div().w(76).flex_none().text_right().text_color(t.dim).child(clock));
    };
    // Only what changes a decision: the plan, and a warning when the numbers can't be trusted.
    return v_flex().gap(14)
      .child(h_flex().items_center().gap(8)
        .child(div().flex_1().text_size(13).font_bold().text_color(t.foreground).child("Claude usage · resets"))
        .when(pool != null, (el) => el.child(div().text_size(11.5).text_color(t.muted).child(`all accounts ∑${pool}% of the week`))))
      .children(accounts.map((a) => v_flex().id(`acct-${a.id}`).gap(4)
        .child(h_flex().gap(8).items_center()
          .child(div().text_size(12.5).font_bold().text_color(a.auth_ok ? t.foreground : t.blocked).child(a.id))
          .child(div().text_size(11).text_color(t.dim).child(PLAN[a.plan] ?? a.plan ?? ""))
          .when(modeWords(a) != null, (el) => el.child(div().text_size(11).text_color(t.muted).child(`${modeMark(a)} ${modeWords(a)}`)))
          .when(a.freshness === "aging" || a.freshness === "stale", (el) => el.child(div().text_size(11).text_color(isStale(a) ? t.ansi3 : t.dim).child(`numbers ${ageWord(a.sampled_at)} old`))))
        .when(forecastWords(a) != null, (el) => el.child(div().text_size(11).text_color(t.ansi3).child(forecastWords(a))))
        .child(row("5h", a.five_hour, a.five_hour_resets_at))
        .child(row("7d", a.seven_day, a.seven_day_resets_at))
        .children(this.issues(t, a.id))))
      .when(!accounts.length, (el) => el.child(div().text_color(t.dim).child("no usage data yet")));
  }

  // The card is the popup (jk-status opens it frameless). Once laid out it knows its real
  // height: it remembers it for the next open, and when the open guessed wrong it re-places
  // itself once so its bottom edge sits 10 px above the clicked field.
  fit(size) {
    const { kind, anchor, height, refit } = props();
    const h = Math.ceil(size.height);
    if (!kind || !anchor || !h) return;
    setShared(`jk.h.${kind}`, h);
    if (refit || Math.abs(h - height) <= 2) return;
    closeOverlay(props().overlay);
    openOverlay(popupSpec({ ...props(), refit: true }, h));
  }

  render() {
    const t = theme();
    return v_flex().id("jk-details").w_full().p(16).gap(8).rounded(10).border_1().border_color(t.border).bg(t.popover).text_color(t.foreground)
      .on_size_change((size) => this.fit(size))
      .on_mouse_down("left", () => {})
      .child(props().kind === "usage" ? this.usage(t) : this.machine(t))
      .child(div().id("close").mt(6).text_size(11).text_color(t.dim).cursor_pointer().hover((s) => s.text_color(t.foreground))
        .on_click(() => closeOverlay(props().overlay)).child("Close · Esc"));
  }
}
