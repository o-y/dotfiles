use crate::appearance::format_text;
use crate::config::domain::AppConfig;
use crate::constants::tmux;
use crate::tabs::retriever::format_directory_path;
use crate::tabs::template::TemplateContext;
use std::path::Path;

/// Parses tmux's `#{pane_active}` flag (`"1"` / `"true"` -> `true`, `"0"` / `""` -> `false`).
pub fn parse_pane_active(raw: &str) -> bool {
    matches!(
        raw.trim().to_ascii_lowercase().as_str(),
        "1" | "true" | "yes" | "on" | "active"
    )
}

/// Renders the minimal pane focus bar (`bottombar_minimal`):
/// - Active pane: rounded accent pill (`● <proc>`) + crisp directory label + active border tint.
/// - Inactive pane: quiet muted text (`○ <proc> · <dir>`) + subtle inactive border tint.
pub fn render(
    process_name: &str,
    working_directory: &str,
    pane_title: &str,
    pane_active: bool,
    config: &AppConfig,
) -> String {
    let working_dir = Path::new(working_directory);
    let ctx = TemplateContext::new(working_dir, process_name, pane_title);

    let proc_label = match config.find_process(process_name) {
        Some(proc_info) => proc_info.resolve_tab_name(process_name, pane_title, &ctx),
        None => process_name.to_string(),
    };
    let proc_display = if proc_label.is_empty() {
        "shell".to_string()
    } else {
        proc_label
    };

    let dir_display = if working_directory.is_empty() {
        String::new()
    } else if let Some(dir_info) = config.find_directory(working_dir) {
        dir_info.resolve_tab_name(working_dir, &ctx)
    } else {
        format_directory_path(working_dir)
    };

    if pane_active {
        let st = &config.bottombar.minimal.active;
        let label = if st.icon.is_empty() {
            proc_display
        } else {
            format!("{} {}", st.icon, proc_display)
        };
        let inner = format_text(&label, Some(&st.fg), st.bold);
        let pill = tmux::format_pill(
            &st.bg,
            tmux::TERMINAL_DEFAULT_BG,
            &st.bg,
            tmux::STATUS_SEP_LEFT,
            &inner,
            tmux::STATUS_SEP_RIGHT,
        );
        if dir_display.is_empty() {
            format!(" {pill} #[fg={}]", st.border_colour)
        } else {
            format!(
                " {pill} #[fg={path},bg={bg}]{dir} #[fg={border}]",
                path = st.path_colour,
                bg = tmux::TERMINAL_DEFAULT_BG,
                dir = dir_display,
                border = st.border_colour
            )
        }
    } else {
        let st = &config.bottombar.minimal.inactive;
        let lead = if st.icon.is_empty() {
            proc_display
        } else {
            format!("{} {}", st.icon, proc_display)
        };
        let text = if dir_display.is_empty() {
            lead
        } else {
            format!("{lead} · {dir_display}")
        };
        format!(
            " #[fg={fg},bg={bg}]{text} #[fg={border}]",
            fg = st.fg,
            bg = tmux::TERMINAL_DEFAULT_BG,
            border = st.border_colour
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_parse_pane_active() {
        assert!(parse_pane_active("1"));
        assert!(parse_pane_active("true"));
        assert!(parse_pane_active("ACTIVE"));
        assert!(!parse_pane_active("0"));
        assert!(!parse_pane_active(""));
        assert!(!parse_pane_active("false"));
    }

    #[test]
    fn test_minimal_active_renders_accent_pill_and_dir() {
        let cfg = AppConfig::default();
        let out = render("zsh", "/tmp/my-project", "", true, &cfg);
        assert!(out.contains("● zsh"));
        assert!(out.contains("my-project"));
        assert!(out.contains("#[bg=blue]"));
        assert!(out.contains("#[fg=blue]"));
        assert!(out.contains(tmux::STATUS_SEP_LEFT));
        assert!(out.contains(tmux::STATUS_SEP_RIGHT));
    }

    #[test]
    fn test_minimal_inactive_renders_muted_header_without_pill() {
        let cfg = AppConfig::default();
        let out = render("zsh", "/tmp/my-project", "", false, &cfg);
        assert!(out.contains("○ zsh · my-project"));
        assert!(!out.contains(tmux::STATUS_SEP_LEFT));
        assert!(out.contains("#58627a"));
        assert!(out.contains("#283145"));
    }

    #[test]
    fn test_minimal_applies_process_naming_rules_from_config() {
        let toml_str = r#"
            [[processes.rules]]
            names = ["cli"]
            icon = "󰚩"
            static_display_name = "jetski"
        "#;
        let cfg = AppConfig::parse_from_str(toml_str).unwrap();
        let out = render("cli", "/tmp/repo", "", true, &cfg);
        assert!(out.contains("● jetski"));
        assert!(out.contains("repo"));
    }

    #[test]
    fn test_minimal_handles_empty_dir_cleanly() {
        let cfg = AppConfig::default();
        let active = render("nvim", "", "", true, &cfg);
        let inactive = render("nvim", "", "", false, &cfg);
        assert!(active.contains("● nvim"));
        assert!(!inactive.contains("·"));
        assert!(inactive.contains("○ nvim"));
    }
}
