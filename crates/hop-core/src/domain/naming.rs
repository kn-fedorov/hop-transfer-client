//! Rules about names: skip patterns, and free names for copies.

/// A free name next to the others: "index 2.html", "index 3.html", ...
pub fn keep_both_name(name: &str, taken: &dyn Fn(&str) -> bool) -> String {
    let (stem, ext) = match name.rfind('.') {
        Some(i) if i > 0 => (&name[..i], &name[i..]),
        _ => (name, ""),
    };
    (2..).map(|n| format!("{stem} {n}{ext}")).find(|c| !taken(c)).unwrap()
}

/// The same for a folder, whose name has no ending: "v1.2 2".
pub fn another_folder(name: &str, taken: &dyn Fn(&str) -> bool) -> String {
    (2..).map(|n| format!("{name} {n}")).find(|c| !taken(c)).unwrap()
}

/// What a copy is called until all of it is there.
pub fn unfinished(name: &str) -> String {
    format!("{name} (unfinished)")
}

/// Glob match with `*` and `?`, case-sensitive, on a single name.
fn glob(pattern: &str, name: &str) -> bool {
    let (p, n): (Vec<char>, Vec<char>) = (pattern.chars().collect(), name.chars().collect());
    let (mut pi, mut ni, mut star, mut mark) = (0, 0, None, 0);
    while ni < n.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == n[ni]) {
            pi += 1;
            ni += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star = Some(pi);
            mark = ni;
            pi += 1;
        } else if let Some(s) = star {
            pi = s + 1;
            mark += 1;
            ni = mark;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

pub fn skip_matches(patterns: &[String], name: &str, is_dir: bool) -> bool {
    patterns.iter().any(|raw| {
        let raw = raw.trim();
        match raw.strip_suffix('/') {
            Some(dir) => is_dir && glob(dir, name),
            None => !raw.is_empty() && glob(raw, name),
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn globs_and_skips() {
        assert!(glob("*.log", "access.log"));
        assert!(!glob("*.log", "access.log.gz"));
        assert!(glob("IMG_??21.jpg", "IMG_4021.jpg"));
        assert!(glob(".DS_Store", ".DS_Store"));
        let p = vec!["node_modules/".to_string(), "*.pem".to_string()];
        assert!(skip_matches(&p, "node_modules", true));
        assert!(!skip_matches(&p, "node_modules", false));
        assert!(skip_matches(&p, "key.pem", false));
    }

    #[test]
    fn keeps_both_with_a_number() {
        let taken = |c: &str| c == "index 2.html";
        assert_eq!(keep_both_name("index.html", &taken), "index 3.html");
        assert_eq!(keep_both_name("Makefile", &|_| false), "Makefile 2");
        assert_eq!(another_folder("v1.2", &|c| c == "v1.2 2"), "v1.2 3");
        assert_eq!(keep_both_name(".htaccess", &|_| false), ".htaccess 2");
    }
}
