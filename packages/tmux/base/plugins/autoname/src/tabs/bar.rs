use crate::config::domain::{AppConfig, TabBarConfig};
use crate::constants::tmux;
use crate::tabs::output::format_pill_with_width;
use crate::tabs::retriever::{TabAppearance, TabRenderOptions};

/// Metadata describing a single tmux window passed via `--tab`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TabEntry {
    pub index: u32,
    pub active: bool,
    pub pane_count: u8,
    pub process_name: String,
    pub working_directory: String,
    pub pane_title: String,
}

#[derive(Debug, Clone)]
struct RenderedTab {
    index: u32,
    pill: String,
    width: usize,
}

/// Parses flattened 6-token `--tab` groups:
/// `<window_index> <window_active> <window_panes> p=<proc> d=<dir> t=<title>`.
pub fn parse_tab_entries(raw_tokens: &[String]) -> Vec<TabEntry> {
    raw_tokens
        .chunks_exact(6)
        .map(|chunk| {
            let index = chunk[0].trim().parse::<u32>().unwrap_or(0);
            let active = matches!(
                chunk[1].trim().to_ascii_lowercase().as_str(),
                "1" | "true" | "yes"
            );
            let pane_count = chunk[2]
                .trim()
                .parse::<u16>()
                .unwrap_or(1)
                .clamp(1, u8::MAX as u16) as u8;
            let process_name = strip_field_prefix(&chunk[3], "p=").to_string();
            let working_directory = strip_field_prefix(&chunk[4], "d=").to_string();
            let pane_title = strip_field_prefix(&chunk[5], "t=").to_string();
            TabEntry {
                index,
                active,
                pane_count,
                process_name,
                working_directory,
                pane_title,
            }
        })
        .collect()
}

fn strip_field_prefix<'a>(token: &'a str, prefix: &str) -> &'a str {
    token.strip_prefix(prefix).unwrap_or(token)
}

/// Renders the complete adaptive, overflow-proof tmux tab bar within `max_width` cells.
///
/// Progressive degradation tiers:
/// - Tier 0: Full untruncated pills (identical to per-tab `tab_pill_*`). Used whenever everything fits.
/// - Tier 1: Active tab full; inactive tabs cap long labels at `max_inactive_width`.
/// - Tier 2: Active tab full; inactive combined tabs drop `dir ›` context; labels cap at `compact_inactive_width`.
/// - Tier 3: Tight inactive labels (`tight_inactive_width`) + whole-pill sliding window anchored on the
///   active tab with clickable rounded overflow counter pills (` N` / `N `).
pub fn render(tabs: &[TabEntry], max_width: usize, config: &AppConfig) -> String {
    if tabs.is_empty() {
        return String::new();
    }

    // Tier 0: 100% full width — zero compression when tabs fit cleanly.
    let tier0 = render_all(tabs, config, |_| TabRenderOptions::default());
    if max_width == 0 || total_width(&tier0) <= max_width {
        return join_rendered(&tier0);
    }

    let bar_cfg = &config.tabs.bar;

    // Tier 1: Keep active tab full; trim only overly long inactive labels.
    let tier1 = render_all(tabs, config, |is_active| {
        if is_active {
            TabRenderOptions::default()
        } else {
            TabRenderOptions {
                max_label_width: Some(bar_cfg.max_inactive_width),
                drop_dir_context: false,
            }
        }
    });
    if total_width(&tier1) <= max_width {
        return join_rendered(&tier1);
    }

    // Tier 2: Keep active tab full; drop `dir ›` context on inactive process tabs & tighten inactive labels.
    let tier2 = render_all(tabs, config, |is_active| {
        if is_active {
            TabRenderOptions::default()
        } else {
            TabRenderOptions {
                max_label_width: Some(bar_cfg.compact_inactive_width),
                drop_dir_context: true,
            }
        }
    });
    if total_width(&tier2) <= max_width {
        return join_rendered(&tier2);
    }

    // Tier 3: Tight inactive pills + whole-pill sliding window with styled overflow counters.
    let active_pos = tabs.iter().position(|t| t.active).unwrap_or(0);
    let mut tier3 = render_all(tabs, config, |is_active| {
        if is_active {
            TabRenderOptions::default()
        } else {
            TabRenderOptions {
                max_label_width: Some(bar_cfg.tight_inactive_width),
                drop_dir_context: true,
            }
        }
    });

    // Only trim the active tab when it dominates a narrow bar (never shrink it on spacious bars).
    let active_soft_cap = (max_width * 45 / 100).max(24);
    if tier3[active_pos].width > active_soft_cap {
        tier3[active_pos] = render_single(
            &tabs[active_pos],
            config,
            TabRenderOptions {
                max_label_width: Some(bar_cfg.max_inactive_width),
                drop_dir_context: false,
            },
        );
    }
    if total_width(&tier3) <= max_width {
        return join_rendered(&tier3);
    }

    // If the active tab is still wider than what fits alongside overflow pills on an ultra-narrow split,
    // gracefully compact it so the active tab + overflow indicators still fit intact.
    let reserved_for_overflow = if tabs.len() > 2 && active_pos > 0 && active_pos + 1 < tabs.len() {
        14
    } else if tabs.len() > 1 {
        7
    } else {
        0
    };
    if tier3[active_pos].width + reserved_for_overflow > max_width {
        let target_label = max_width
            .saturating_sub(reserved_for_overflow + 4)
            .max(4);
        tier3[active_pos] = render_single(
            &tabs[active_pos],
            config,
            TabRenderOptions {
                max_label_width: Some(target_label),
                drop_dir_context: true,
            },
        );
    }

    render_sliding_window(&tier3, active_pos, max_width, bar_cfg)
}

fn render_all<F>(tabs: &[TabEntry], config: &AppConfig, mut opts_for: F) -> Vec<RenderedTab>
where
    F: FnMut(bool) -> TabRenderOptions,
{
    tabs.iter()
        .map(|tab| render_single(tab, config, opts_for(tab.active)))
        .collect()
}

fn render_single(tab: &TabEntry, config: &AppConfig, opts: TabRenderOptions) -> RenderedTab {
    let appearance = TabAppearance::compute_with_options(
        &tab.process_name,
        &tab.working_directory,
        tab.pane_count,
        &tab.pane_title,
        config,
        opts,
    );
    let (pill, width) = format_pill_with_width(&appearance, tab.active);
    let clickable = format!("#[range=window|{}]{}#[norange]", tab.index, pill);
    RenderedTab {
        index: tab.index,
        pill: clickable,
        width,
    }
}

fn total_width(items: &[RenderedTab]) -> usize {
    if items.is_empty() {
        return 0;
    }
    items.iter().map(|t| t.width).sum::<usize>() + items.len().saturating_sub(1)
}

fn join_rendered(items: &[RenderedTab]) -> String {
    let mut out = String::new();
    for (idx, item) in items.iter().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        out.push_str(&item.pill);
    }
    out
}

fn render_sliding_window(
    tabs: &[RenderedTab],
    active_pos: usize,
    max_width: usize,
    cfg: &TabBarConfig,
) -> String {
    let n = tabs.len();
    let mut left = active_pos;
    let mut right = active_pos;

    let window_width = |l: usize, r: usize| -> usize {
        let tabs_w: usize = tabs[l..=r].iter().map(|t| t.width).sum::<usize>() + (r - l);
        let left_extra = if l > 0 {
            overflow_pill_width(l, &cfg.left_icon) + 1
        } else {
            0
        };
        let right_extra = if r + 1 < n {
            overflow_pill_width(n - 1 - r, &cfg.right_icon) + 1
        } else {
            0
        };
        tabs_w + left_extra + right_extra
    };

    // Expand outward around the active tab while preserving balanced context on both sides.
    loop {
        let can_left = left > 0 && window_width(left - 1, right) <= max_width;
        let can_right = right + 1 < n && window_width(left, right + 1) <= max_width;

        match (can_left, can_right) {
            (true, true) => {
                let left_span = active_pos - left;
                let right_span = right - active_pos;
                if left_span < right_span {
                    left -= 1;
                } else {
                    right += 1;
                }
            }
            (true, false) => left -= 1,
            (false, true) => right += 1,
            (false, false) => break,
        }
    }

    let mut parts: Vec<String> = Vec::with_capacity((right - left + 1) + 2);

    let hidden_left = left;
    let hidden_right = n - 1 - right;
    let active_only_fits_overflow = window_width(left, right) <= max_width;

    if hidden_left > 0 && active_only_fits_overflow {
        parts.push(format_overflow_left(hidden_left, tabs[left - 1].index, cfg));
    }
    for tab in &tabs[left..=right] {
        parts.push(tab.pill.clone());
    }
    if hidden_right > 0 && active_only_fits_overflow {
        parts.push(format_overflow_right(
            hidden_right,
            tabs[right + 1].index,
            cfg,
        ));
    }

    parts.join(" ")
}

fn overflow_pill_width(count: usize, icon: &str) -> usize {
    //  (1) + icon + space (1) + digits +  (1)
    let digits = count.to_string().len();
    2 + display_width_plain(icon) + 1 + digits
}

fn format_overflow_left(count: usize, target_window_index: u32, cfg: &TabBarConfig) -> String {
    let inner = format!(
        "#[fg={accent}]{icon} #[fg={fg}]#[bold]{count}#[nobold]",
        accent = cfg.overflow_accent,
        icon = cfg.left_icon,
        fg = cfg.overflow_fg,
        count = count
    );
    let pill = tmux::format_pill(
        &cfg.overflow_bg,
        tmux::TERMINAL_BG,
        &cfg.overflow_bg,
        tmux::WINDOW_SEP_LEFT,
        &inner,
        tmux::WINDOW_SEP_RIGHT,
    );
    format!("#[range=window|{}]{}#[norange]", target_window_index, pill)
}

fn format_overflow_right(count: usize, target_window_index: u32, cfg: &TabBarConfig) -> String {
    let inner = format!(
        "#[fg={fg}]#[bold]{count}#[nobold] #[fg={accent}]{icon}",
        fg = cfg.overflow_fg,
        count = count,
        accent = cfg.overflow_accent,
        icon = cfg.right_icon
    );
    let pill = tmux::format_pill(
        &cfg.overflow_bg,
        tmux::TERMINAL_BG,
        &cfg.overflow_bg,
        tmux::WINDOW_SEP_LEFT,
        &inner,
        tmux::WINDOW_SEP_RIGHT,
    );
    format!("#[range=window|{}]{}#[norange]", target_window_index, pill)
}

/// Computes the terminal display cell width of a single Unicode scalar value.
/// Nerd Font PUA glyphs are measured as 1 cell (matching tmux `utf8_width` and Ghostty).
pub(crate) fn char_display_width(c: char) -> usize {
    let cp = c as u32;
    if c.is_control()
        || matches!(
            cp,
            0x0300..=0x036F
                | 0x1AB0..=0x1AFF
                | 0x1DC0..=0x1DFF
                | 0x200B..=0x200F
                | 0x2028..=0x202F
                | 0x20D0..=0x20FF
                | 0xFE00..=0xFE0F
                | 0xFE20..=0xFE2F
                | 0xE0100..=0xE01EF
        )
    {
        return 0;
    }

    // Nerd Font & Powerline Private Use Areas render as 1 terminal cell.
    if matches!(cp, 0xE000..=0xF8FF | 0xF0000..=0xFFFFD | 0x100000..=0x10FFFD) {
        return 1;
    }

    // East Asian Wide / Fullwidth and standard emoji blocks.
    if matches!(
        cp,
        0x1100..=0x115F
            | 0x2E80..=0x303E
            | 0x3041..=0x33FF
            | 0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xA000..=0xA4CF
            | 0xAC00..=0xD7A3
            | 0xF900..=0xFAFF
            | 0xFE10..=0xFE19
            | 0xFE30..=0xFE6F
            | 0xFF01..=0xFF60
            | 0xFFE0..=0xFFE6
            | 0x1F300..=0x1FAFF
            | 0x20000..=0x3FFFD
    ) {
        return 2;
    }

    1
}

/// Computes the terminal cell width of a plain string (no tmux `#[...]` directives).
pub(crate) fn display_width_plain(s: &str) -> usize {
    s.chars().map(char_display_width).sum()
}

/// Computes the rendered terminal cell width of a tmux-styled string,
/// ignoring `#[...]` style directives.
pub(crate) fn display_width_tmux(s: &str) -> usize {
    let mut width = 0;
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '#' && chars.peek() == Some(&'[') {
            chars.next();
            let mut depth = 1usize;
            for inner in chars.by_ref() {
                if inner == '[' {
                    depth += 1;
                } else if inner == ']' {
                    depth -= 1;
                    if depth == 0 {
                        break;
                    }
                }
            }
            continue;
        }
        width += char_display_width(c);
    }
    width
}

/// Truncates a string to at most `max_width` terminal cells, appending `…` when shortened
/// and trimming any dangling whitespace immediately before the ellipsis.
pub(crate) fn truncate_to_width(s: &str, max_width: usize) -> String {
    if display_width_plain(s) <= max_width {
        return s.to_string();
    }
    if max_width == 0 {
        return String::new();
    }
    if max_width == 1 {
        return "…".to_string();
    }

    let limit = max_width - 1;
    let mut out = String::new();
    let mut used = 0;
    for c in s.chars() {
        let w = char_display_width(c);
        if used + w > limit {
            break;
        }
        out.push(c);
        used += w;
    }
    let trimmed = out.trim_end_matches(|c: char| c.is_whitespace() || matches!(c, '_' | '-' | '.'));
    if trimmed.is_empty() {
        format!("{}…", out.trim_end())
    } else {
        format!("{trimmed}…")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_config() -> AppConfig {
        let toml_str = r###"
            [style.font]
            bold = true
            text_colour = "match_icon"

            [style.process_divider]
            symbol = "›"
            colour = "#c3c7d8"

            [style.badge_divider]
            symbol = "│"
            colour = "#c3c7d8"

            [panes]
            enabled = true
            icon = "󰝘"
            colour = "match_left"

            [[directories.rules]]
            path = "/"
            icon = ""
            colour = "#f3f59d"
            process_context = true

            [[processes.rules]]
            names = ["zsh", "bash"]
            icon = ""
            ignored = true

            [[processes.rules]]
            names = ["nvim"]
            icon = ""
            colour = "#81c8be"

            [[processes.rules]]
            names = ["btop"]
            icon = ""
            colour = "#8caaee"
        "###;
        AppConfig::parse_from_str(toml_str).expect("valid config")
    }

    fn make_tab(index: u32, active: bool, panes: u8, proc: &str, dir: &str) -> TabEntry {
        TabEntry {
            index,
            active,
            pane_count: panes,
            process_name: proc.to_string(),
            working_directory: dir.to_string(),
            pane_title: String::new(),
        }
    }

    fn rendered_visible_width(rendered: &str) -> usize {
        // Replace tmux pill cap variables with single-cell glyphs before measuring.
        let expanded = rendered
            .replace(tmux::WINDOW_SEP_LEFT, "")
            .replace(tmux::WINDOW_SEP_RIGHT, "");
        display_width_tmux(&expanded)
    }

    #[test]
    fn test_parse_tab_entries_handles_prefixes_spaces_and_dashes() {
        let raw = vec![
            "1".into(),
            "0".into(),
            "1".into(),
            "p=-zsh".into(),
            "d=/tmp/garden images".into(),
            "t=--help".into(),
            "2".into(),
            "1".into(),
            "3".into(),
            "p=nvim".into(),
            "d=/Users/zv/dotfiles".into(),
            "t=init.lua".into(),
        ];
        let entries = parse_tab_entries(&raw);
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].index, 1);
        assert!(!entries[0].active);
        assert_eq!(entries[0].process_name, "-zsh");
        assert_eq!(entries[0].working_directory, "/tmp/garden images");
        assert_eq!(entries[0].pane_title, "--help");
        assert_eq!(entries[1].index, 2);
        assert!(entries[1].active);
        assert_eq!(entries[1].pane_count, 3);
    }

    #[test]
    fn test_truncate_to_width_trims_trailing_space_before_ellipsis() {
        assert_eq!(truncate_to_width("dotfiles", 14), "dotfiles");
        assert_eq!(truncate_to_width("biancapurdiephotography", 14), "biancapurdiep…");
        assert_eq!(truncate_to_width("garden images", 8), "garden…");
    }

    #[test]
    fn test_tier0_zero_compression_when_few_tabs_fit() {
        let cfg = sample_config();
        let tabs = vec![
            make_tab(1, false, 1, "zsh", "/tmp/biancapurdiephotography"),
            make_tab(2, true, 1, "nvim", "/tmp/dotfiles"),
            make_tab(3, false, 3, "zsh", "/tmp/ladalyumos"),
        ];
        let out = render(&tabs, 160, &cfg);
        // Full directory names preserved untouched — zero ellipses, zero overflow pills!
        assert!(out.contains("biancapurdiephotography"));
        assert!(out.contains("dotfiles"));
        assert!(out.contains("nvim"));
        assert!(out.contains("ladalyumos"));
        assert!(!out.contains('…'));
        assert!(!out.contains(&cfg.tabs.bar.left_icon));
        assert!(!out.contains(&cfg.tabs.bar.right_icon));
        assert!(out.contains("#[range=window|1]"));
        assert!(out.contains("#[range=window|2]"));
        assert!(out.contains("#[range=window|3]"));
    }

    #[test]
    fn test_tier1_trims_long_inactive_tabs_while_keeping_active_full() {
        let cfg = sample_config();
        let tabs = vec![
            make_tab(1, false, 1, "zsh", "/tmp/biancapurdiephotography"),
            make_tab(2, false, 1, "zsh", "/tmp/joakim__karlsson"),
            make_tab(3, true, 1, "nvim", "/tmp/very_long_active_directory"),
            make_tab(4, false, 1, "zsh", "/tmp/dotfiles"),
        ];
        // Pick a budget tighter than Tier 0 but comfortably fitting Tier 1.
        let tier0_w = rendered_visible_width(&render(&tabs, 400, &cfg));
        let budget = tier0_w - 6;
        let out = render(&tabs, budget, &cfg);

        assert!(rendered_visible_width(&out) <= budget);
        // Active tab stays 100% full!
        assert!(out.contains("very_long_active_directory"));
        assert!(out.contains("nvim"));
        // Long inactive directory is gently trimmed, short one stays intact.
        assert!(out.contains("biancapurdiep…"));
        assert!(out.contains("dotfiles"));
        assert!(!out.contains(&cfg.tabs.bar.left_icon));
        assert!(!out.contains(&cfg.tabs.bar.right_icon));
    }

    #[test]
    fn test_tier2_drops_dir_context_on_inactive_process_tabs() {
        let cfg = sample_config();
        let tabs = vec![
            make_tab(1, false, 1, "nvim", "/tmp/biancapurdiephotography"),
            make_tab(2, false, 1, "btop", "/tmp/dotfiles"),
            make_tab(3, true, 1, "nvim", "/tmp/jorhadoq_ai"),
            make_tab(4, false, 1, "btop", "/tmp/garden images"),
            make_tab(5, false, 1, "zsh", "/tmp/ladalyumos"),
        ];
        let budget = 75;
        let out = render(&tabs, budget, &cfg);

        assert!(rendered_visible_width(&out) <= budget);
        // Active tab keeps its full dir › proc context!
        assert!(out.contains("jorhadoq_ai"));
        assert!(out.contains("›"));
        // Inactive process tabs collapsed cleanly to process-only without biancapurdie...
        assert!(!out.contains("biancapurdie"));
        assert!(out.contains("btop"));
        assert!(out.contains("ladalyumos"));
        assert!(!out.contains(&cfg.tabs.bar.right_icon));
    }

    #[test]
    fn test_tier3_sliding_window_with_overflow_pills_all_positions() {
        let cfg = sample_config();
        let make_many = |active_idx: u32| -> Vec<TabEntry> {
            (1..=14)
                .map(|i| {
                    let proc = if i % 3 == 0 { "nvim" } else { "zsh" };
                    make_tab(i, i == active_idx, 1, proc, &format!("/tmp/project_{i:02}_workspace"))
                })
                .collect()
        };

        let budget = 78;

        // 1. Active at start -> right overflow pill only, clicks next hidden tab.
        let start_out = render(&make_many(1), budget, &cfg);
        assert!(rendered_visible_width(&start_out) <= budget);
        assert!(!start_out.contains(&cfg.tabs.bar.left_icon));
        assert!(start_out.contains(&cfg.tabs.bar.right_icon));
        assert!(start_out.contains("project_01_workspace"));

        // 2. Active in middle -> both left and right overflow pills, zero clipped pills.
        let mid_out = render(&make_many(7), budget, &cfg);
        assert!(rendered_visible_width(&mid_out) <= budget);
        assert!(mid_out.contains(&cfg.tabs.bar.left_icon));
        assert!(mid_out.contains(&cfg.tabs.bar.right_icon));
        assert!(mid_out.contains("project_07_workspace"));
        // Every opening cap must match a closing cap (never a sliced pill).
        assert_eq!(
            mid_out.matches(tmux::WINDOW_SEP_LEFT).count(),
            mid_out.matches(tmux::WINDOW_SEP_RIGHT).count()
        );

        // 3. Active at end -> left overflow pill only.
        let end_out = render(&make_many(14), budget, &cfg);
        assert!(rendered_visible_width(&end_out) <= budget);
        assert!(end_out.contains(&cfg.tabs.bar.left_icon));
        assert!(!end_out.contains(&cfg.tabs.bar.right_icon));
        assert!(end_out.contains("project_14_workspace"));
    }

    #[test]
    fn test_overflow_pills_target_adjacent_hidden_window_indices() {
        let cfg = sample_config();
        let tabs: Vec<TabEntry> = (1..=12)
            .map(|i| make_tab(i, i == 6, 1, "zsh", &format!("/tmp/dir_{i:02}")))
            .collect();
        let budget = 50;
        let out = render(&tabs, budget, &cfg);
        assert!(rendered_visible_width(&out) <= budget);
        assert!(out.contains(&cfg.tabs.bar.left_icon));
        assert!(out.contains(&cfg.tabs.bar.right_icon));
        // Active window 6 must be present and clickable.
        assert!(out.contains("#[range=window|6]"));
        // Balanced caps guaranteed.
        assert_eq!(
            out.matches(tmux::WINDOW_SEP_LEFT).count(),
            out.matches(tmux::WINDOW_SEP_RIGHT).count()
        );
    }
}
