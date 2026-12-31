use crate::appearance::format_text;
use crate::config::domain::{AppConfig, SessionKindStyle};
use crate::constants::tmux;
use crate::RetrieveTarget;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionKind {
    Primary,
    Persisted,
    Ephemeral,
}

impl SessionKind {
    pub fn parse(raw: &str, session_name: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "primary" | "home" => Self::Primary,
            "ephemeral" | "temp" => Self::Ephemeral,
            "persisted" | "pinned" => Self::Persisted,
            _ if session_name.eq_ignore_ascii_case("home") => Self::Primary,
            _ => Self::Persisted,
        }
    }
}

fn style_for<'a>(kind: SessionKind, config: &'a AppConfig) -> &'a SessionKindStyle {
    match kind {
        SessionKind::Primary => &config.session.primary,
        SessionKind::Persisted => &config.session.persisted,
        SessionKind::Ephemeral => &config.session.ephemeral,
    }
}

pub fn render(
    target: RetrieveTarget,
    session_name: &str,
    session_kind: &str,
    session_prefix: &str,
    config: &AppConfig,
) -> String {
    let kind = SessionKind::parse(session_kind, session_name);
    let style = style_for(kind, config);
    let display = session_name.to_ascii_lowercase();

    let label = if style.icon.is_empty() {
        display
    } else {
        format!("{} {}", style.icon, display)
    };
    let text = format_text(&label, Some(&style.fg), style.bold);
    let inner = if session_prefix.is_empty() {
        text
    } else {
        format!("#[fg={}]{}{}", style.fg, session_prefix, text)
    };

    match target {
        RetrieveTarget::SessionFormatted => inner,
        RetrieveTarget::SessionPill => {
            let pill = tmux::format_pill(
                &style.bg,
                tmux::TERMINAL_BG,
                &style.bg,
                tmux::STATUS_SEP_LEFT,
                &inner,
                tmux::STATUS_SEP_RIGHT,
            );
            format!("{pill} ")
        }
        _ => unreachable!(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_session_kind_parsing() {
        assert_eq!(SessionKind::parse("primary", "home"), SessionKind::Primary);
        assert_eq!(SessionKind::parse("ephemeral", "gawi"), SessionKind::Ephemeral);
        assert_eq!(SessionKind::parse("persisted", "work"), SessionKind::Persisted);
        assert_eq!(SessionKind::parse("", "home"), SessionKind::Primary);
        assert_eq!(SessionKind::parse("", "work"), SessionKind::Persisted);
    }

    #[test]
    fn test_session_pill_visual_distinction() {
        let cfg = AppConfig::default();
        let primary = render(RetrieveTarget::SessionPill, "home", "primary", "", &cfg);
        let persisted = render(RetrieveTarget::SessionPill, "work", "persisted", "", &cfg);
        let ephemeral = render(RetrieveTarget::SessionPill, "GAWI", "ephemeral", "", &cfg);

        assert!(primary.contains("#8caaee"));
        assert!(primary.contains("󰋜 home"));
        assert!(persisted.contains("#8caaee"));
        assert!(persisted.contains("󰐃 work"));
        assert!(ephemeral.contains("#303446"));
        assert!(ephemeral.contains("#a6adc8"));
        assert!(ephemeral.contains("󰊠 gawi"));
    }
}
