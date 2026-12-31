use clap::{Parser, ValueEnum};

pub mod appearance;
pub mod bottombar;
pub mod config;
pub mod constants;
pub mod session;
pub mod tabs;
pub mod vcs;

#[derive(ValueEnum, Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetrieveTarget {
    #[value(name = "bottombar_formatted")]
    BottombarFormatted,
    #[value(name = "bottombar_pill")]
    BottombarPill,
    #[value(name = "bottombar_minimal")]
    BottombarMinimal,
    #[value(name = "session_formatted")]
    SessionFormatted,
    #[value(name = "session_pill")]
    SessionPill,
    #[value(name = "tab_icon")]
    TabIcon,
    #[value(name = "tab_name")]
    TabName,
    #[value(name = "tab_colour")]
    TabColour,
    #[value(name = "tab_formatted")]
    TabFormatted,
    #[value(name = "tab_pill_active")]
    TabPillActive,
    #[value(name = "tab_pill_inactive")]
    TabPillInactive,
    #[value(name = "tab_bar")]
    TabBar,
    #[value(name = "vcs_icon")]
    VcsIcon,
    #[value(name = "vcs_branch")]
    VcsBranch,
    #[value(name = "vcs_colour")]
    VcsColour,
    #[value(name = "vcs_formatted")]
    VcsFormatted,
    #[value(name = "vcs_pill")]
    VcsPill,
}

#[derive(Parser, Debug, PartialEq, Eq)]
#[command(version, about, long_about = None)]
pub struct Args {
    #[arg(
        short = 'p',
        long,
        default_value = "",
        help = "Name of the currently running process (e.g. zsh, cargo, nvim, gradle, etc.)"
    )]
    pub process_name: String,

    #[arg(
        short = 'd',
        long,
        default_value = "",
        help = "The current working directory of the pane"
    )]
    pub working_directory: String,

    #[arg(
        short = 's',
        long,
        default_value = "",
        help = "Current tmux session name (#{session_name})"
    )]
    pub session_name: String,

    #[arg(
        short = 'k',
        long,
        default_value = "",
        help = "Session persistence kind (primary | persisted | ephemeral)"
    )]
    pub session_kind: String,

    #[arg(
        long,
        default_value = "",
        help = "Optional leading session prefix (e.g. suspended icon)"
    )]
    pub session_prefix: String,

    #[arg(
        short = 'c',
        long,
        help = "The number of panes open in the current window",
        default_value_t = 1,
        value_parser = clap::value_parser!(u8).range(1..)
    )]
    pub pane_count: u8,

    #[arg(
        short = 't',
        long,
        help = "The current title of the pane (#{pane_title})",
        default_value = ""
    )]
    pub pane_title: String,

    #[arg(
        short = 'P',
        long,
        help = "The process ID (PID) of the current pane (#{pane_pid})"
    )]
    pub pane_pid: Option<u32>,

    #[arg(
        long = "pane-active",
        default_value = "0",
        help = "Whether the target pane is active (#{pane_active}: 1/0)"
    )]
    pub pane_active: String,

    #[arg(
        long = "max-width",
        allow_hyphen_values = true,
        help = "Available cell width budget for tab_bar rendering (omit or 0 for unlimited)"
    )]
    pub max_width: Option<i32>,

    #[arg(
        long = "tab",
        num_args = 6,
        action = clap::ArgAction::Append,
        value_names = ["INDEX", "ACTIVE", "PANES", "PROC", "DIR", "TITLE"],
        help = "Window metadata tuple for tab_bar (repeatable: idx active panes p=... d=... t=...)"
    )]
    pub tabs: Vec<String>,

    #[arg(
        short = 'r',
        long,
        help = "Defines what metadata should be retrieved given the process name and directory"
    )]
    pub retrieve: RetrieveTarget,

    #[arg(
        short = 'v',
        long,
        help = "Whether to enable verbose logging",
        default_value_t = false
    )]
    pub verbose: bool,
}

fn main() {
    let args = Args::parse();

    match args.retrieve {
        RetrieveTarget::SessionFormatted | RetrieveTarget::SessionPill => {
            let app_config = config::parser::AppConfig::load_or_default();
            println!(
                "{}",
                session::render(
                    args.retrieve,
                    &args.session_name,
                    &args.session_kind,
                    &args.session_prefix,
                    &app_config
                )
            );
        }
        RetrieveTarget::VcsIcon
        | RetrieveTarget::VcsBranch
        | RetrieveTarget::VcsColour
        | RetrieveTarget::VcsFormatted
        | RetrieveTarget::VcsPill => {
            println!("{}", vcs::output::render(args.retrieve, &args.working_directory));
        }
        RetrieveTarget::BottombarMinimal => {
            let app_config = config::parser::AppConfig::load_or_default();
            let active = bottombar::minimal::parse_pane_active(&args.pane_active);
            println!(
                "{}",
                bottombar::minimal::render(
                    &args.process_name,
                    &args.working_directory,
                    &args.pane_title,
                    active,
                    &app_config
                )
            );
        }
        RetrieveTarget::BottombarFormatted | RetrieveTarget::BottombarPill => {
            println!(
                "{}",
                bottombar::output::render(
                    args.retrieve,
                    args.pane_pid,
                    &args.working_directory,
                    &args.process_name
                )
            );
        }
        RetrieveTarget::TabBar => {
            let app_config = config::parser::AppConfig::load_or_default();
            let entries = tabs::bar::parse_tab_entries(&args.tabs);
            let max_width = match args.max_width {
                None | Some(0) => 0,
                Some(n) if n < 0 => 1,
                Some(n) => n as usize,
            };
            println!(
                "{}",
                tabs::bar::render(&entries, max_width, &app_config)
            );
        }
        RetrieveTarget::TabIcon
        | RetrieveTarget::TabName
        | RetrieveTarget::TabColour
        | RetrieveTarget::TabFormatted
        | RetrieveTarget::TabPillActive
        | RetrieveTarget::TabPillInactive => match config::parser::AppConfig::load() {
            Ok(app_config) => {
                println!(
                    "{}",
                    tabs::output::render(
                        args.retrieve,
                        &args.process_name,
                        &args.working_directory,
                        args.pane_count,
                        &args.pane_title,
                        &app_config
                    )
                );
            }
            Err(e) => {
                if args.verbose {
                    eprintln!("[autoname] encountered exception: {}", e);
                }
                println!("{}", tabs::output::render_error(args.retrieve));
                std::process::exit(1);
            }
        },
    }
}