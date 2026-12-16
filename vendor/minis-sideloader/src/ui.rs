//! The console: plain lines, and the questions the run asks.
//!
//! Everything here writes to stdout and reads one line at a time from stdin, so
//! the tool works the same in Open Minis's terminal, in a pipe from another
//! program (a Telegram bot, a shell script), or on a desktop. A prompt that
//! gets end-of-file gives `None`, which the caller turns into "the user
//! stopped", never into a guess.

use std::io::{IsTerminal, Write as _};
use std::sync::atomic::{AtomicBool, Ordering};

/// Plain output: one machine-readable line per event, for a pipe (a Telegram
/// bot reading the run) instead of a person reading a screen. Set once from
/// `--plain`; every line below changes shape with it.
static PLAIN: AtomicBool = AtomicBool::new(false);

pub fn set_plain(on: bool) {
    PLAIN.store(on, Ordering::SeqCst);
}

fn plain() -> bool {
    PLAIN.load(Ordering::SeqCst)
}

/// One hint above a code prompt.
pub enum Hint {
    Plain(String),
    Warning(String),
}

/// What was typed at a code prompt.
pub enum CodeAnswer {
    /// The code itself.
    Code(String),
    /// Stop the run.
    Cancel,
    /// Ask for another way to get the code.
    More,
}

/// Whether a person is at the terminal. With a pipe there is one answer per
/// line and nobody to ask again, so prompts read a line as it comes.
pub fn interactive() -> bool {
    std::io::stdin().is_terminal()
}

pub fn header(version: &str, subtitle: &str) {
    println!("sideloader {version}");
    if !plain() {
        println!("{subtitle}");
    }
}

pub fn plan(names: &[&str], total: usize) {
    if plain() {
        return;
    }
    let steps: Vec<String> = names
        .iter()
        .enumerate()
        .map(|(i, name)| format!("{} {name}", i + 1))
        .collect();
    println!();
    println!("  {}/{} steps: {}", names.len(), total, steps.join(" · "));
}

pub fn step(number: usize, text: &str) {
    if plain() {
        println!("step {number}: {text}");
        return;
    }
    println!();
    println!("[{number}] {text}");
}

pub fn done(text: &str) {
    if plain() {
        println!("done: {text}");
        return;
    }
    println!("    done: {text}");
}

/// `OK ` in plain mode: the bot reads `OK signed X as Y` and
/// `OK X installed (bundle.id)` straight off these lines.
pub fn ok(text: &str) {
    if plain() {
        println!("OK {text}");
        return;
    }
    println!("    ok: {text}");
}

pub fn detail(text: &str) {
    if plain() {
        println!("  {text}");
        return;
    }
    println!("      {text}");
}

pub fn status(text: &str) {
    println!("    {text}");
}

/// The same as `status`: there is no live screen to keep tidy.
pub fn activity(text: &str) {
    println!("    {text}");
}

pub fn warn(text: &str) {
    if plain() {
        println!("! {text}");
        return;
    }
    println!("    ! {text}");
}

pub fn note(text: &str) {
    if plain() {
        println!("note: {text}");
        return;
    }
    println!("    note: {text}");
}

/// A byte count for `progress`, as "12.3 MB".
pub fn megabytes(bytes: u64) -> String {
    format!("{:.1} MB", bytes as f64 / 1_048_576.0)
}

pub fn progress(label: &str, done: u64, total: u64) {
    if total == 0 {
        return;
    }
    percent(label, done.saturating_mul(100) / total);
}

/// A percentage on one line, rewritten in place. Never in plain mode: a pipe
/// reads lines, not a line being rewritten.
pub fn percent(label: &str, pct: u64) {
    if plain() {
        return;
    }
    print!("\r    {label} {pct}%");
    let _ = std::io::stdout().flush();
}

pub fn progress_end() {
    if plain() {
        return;
    }
    println!();
}

pub fn failure(advice: &str, raw: &str) {
    if !plain() {
        println!();
    }
    println!("failed: {advice}");
    if !raw.is_empty() {
        for line in raw.lines() {
            println!("    {line}");
        }
    }
}

pub fn finish(title: &str, lines: &[&str]) {
    if plain() {
        println!("done: {title}");
        return;
    }
    println!();
    println!("{title}");
    for line in lines {
        println!("  {line}");
    }
}

/// Read one line. `None` at end of input.
fn read_line() -> Option<String> {
    let mut line = String::new();
    match std::io::stdin().read_line(&mut line) {
        Ok(0) => None,
        Ok(_) => Some(line.trim_end_matches(['\r', '\n']).to_string()),
        Err(_) => None,
    }
}

fn show(prompt: &str) {
    print!("{prompt}");
    let _ = std::io::stdout().flush();
}

/// One line, as typed, with `prompt` in front of it.
pub fn ask(prompt: &str) -> Option<String> {
    show(prompt);
    read_line()
}

/// A question with its own little header: `title`, then what's wanted and
/// where it comes from, then the prompt.
pub fn ask_text(title: &str, label: &str, hint: &str, prompt: &str) -> Option<String> {
    println!();
    println!("    {title}");
    println!("    {label}: {hint}");
    ask(prompt)
}

/// The password, not shown. With a pipe it's read as a plain line, since there
/// is no terminal to turn the echo off on.
pub fn ask_secret(
    title: &str,
    label: &str,
    hint: &str,
    prompt: &str,
) -> std::io::Result<Option<String>> {
    if !interactive() {
        return Ok(ask_text(title, label, hint, prompt));
    }
    println!();
    println!("    {title}");
    println!("    {label}: {hint}");
    show(prompt);
    let read = rpassword::read_password()?;
    Ok(Some(read))
}

/// A code (a two-factor code, a transfer code): digits, typed short.
pub fn ask_code(title: &str, label: &str, hint: &str, prompt: &str) -> Option<String> {
    ask_text(title, label, hint, prompt)
}

/// A code, or a word to get another way to receive it.
pub fn ask_code_or_more(title: &str, label: &str, hints: &[Hint]) -> Option<CodeAnswer> {
    println!();
    println!("    {title}");
    for hint in hints {
        match hint {
            Hint::Plain(text) => println!("    {text}"),
            Hint::Warning(text) => println!("    ! {text}"),
        }
    }
    println!("    Type the code, or `more` for another way to get it, or `q` to stop.");
    let line = ask(&format!("{label}: "))?;
    let lower = line.trim().to_ascii_lowercase();
    if lower == "q" || lower == "quit" || lower == "cancel" {
        return Some(CodeAnswer::Cancel);
    }
    if lower == "more" || lower == "m" {
        return Some(CodeAnswer::More);
    }
    let digits: String = line.chars().filter(char::is_ascii_digit).collect();
    if digits.is_empty() {
        // Anything else is not a code, and saying so beats sending it.
        warn("That isn't a code.");
        return ask_code_or_more(title, label, hints);
    }
    Some(CodeAnswer::Code(digits))
}

/// A numbered list, one answer. `None` on end of input, a cancelled menu, or
/// an answer outside the list after a few tries.
pub fn choose(title: &str, labels: &[String]) -> Option<usize> {
    println!();
    println!("    {title}");
    for (i, label) in labels.iter().enumerate() {
        println!("    {}) {label}", i + 1);
    }
    for _ in 0..5 {
        let line = ask("Number: ")?;
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed == "q" {
            return None;
        }
        if let Some(index) = trimmed
            .parse::<usize>()
            .ok()
            .and_then(|n| n.checked_sub(1))
            .filter(|n| *n < labels.len())
        {
            return Some(index);
        }
        warn(&format!("Type a number from 1 to {}.", labels.len()));
    }
    None
}

/// A yes/no question. End of input means the default, which is `no` wherever
/// it's asked here unless said otherwise.
pub fn confirm(question: &str, default: bool) -> bool {
    let shown = if default { "[Y/n]" } else { "[y/N]" };
    match ask(&format!("    {question} {shown} ")) {
        None => default,
        Some(answer) => match answer.trim().to_ascii_lowercase().as_str() {
            "y" | "yes" | "т" | "так" | "д" | "да" => true,
            "n" | "no" | "н" | "ні" | "нет" => false,
            "" => default,
            _ => default,
        },
    }
}

