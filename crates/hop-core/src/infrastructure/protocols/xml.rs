//! A small, forgiving reader for the XML that WebDAV and S3 servers send.
//!
//! Both only need "the text inside element X, within each element Y", so this
//! turns a document into a flat list of start/end/text tokens with namespace
//! prefixes removed. No DTDs, no external entities: nothing a hostile server
//! could use to make Hop fetch or expand anything.

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Token {
    Start(String),
    End(String),
    Text(String),
}

/// "D:href" -> "href".
fn local(name: &str) -> &str {
    name.rsplit(':').next().unwrap_or(name)
}

pub fn unescape(s: &str) -> String {
    if !s.contains('&') {
        return s.to_string();
    }
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(i) = rest.find('&') {
        out.push_str(&rest[..i]);
        rest = &rest[i..];
        let Some(end) = rest.find(';').filter(|&e| e <= 10) else {
            out.push('&');
            rest = &rest[1..];
            continue;
        };
        let ent = &rest[1..end];
        let ch = match ent {
            "amp" => Some('&'),
            "lt" => Some('<'),
            "gt" => Some('>'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            _ if ent.starts_with("#x") || ent.starts_with("#X") => u32::from_str_radix(&ent[2..], 16).ok().and_then(char::from_u32),
            _ if ent.starts_with('#') => ent[1..].parse().ok().and_then(char::from_u32),
            _ => None,
        };
        match ch {
            Some(c) => {
                out.push(c);
                rest = &rest[end + 1..];
            }
            None => {
                out.push('&');
                rest = &rest[1..];
            }
        }
    }
    out.push_str(rest);
    out
}

pub fn tokens(doc: &str) -> Vec<Token> {
    let mut out = Vec::new();
    let mut rest = doc;
    while !rest.is_empty() {
        let Some(lt) = rest.find('<') else {
            push_text(&mut out, rest);
            break;
        };
        push_text(&mut out, &rest[..lt]);
        rest = &rest[lt..];
        if let Some(body) = rest.strip_prefix("<![CDATA[") {
            let end = body.find("]]>").unwrap_or(body.len());
            out.push(Token::Text(body[..end].to_string()));
            rest = body.get(end + 3..).unwrap_or("");
        } else if rest.starts_with("<!--") {
            rest = rest.find("-->").map(|e| &rest[e + 3..]).unwrap_or("");
        } else if rest.starts_with("<?") || rest.starts_with("<!") {
            rest = rest.find('>').map(|e| &rest[e + 1..]).unwrap_or("");
        } else {
            let Some(gt) = rest.find('>') else { break };
            let tag = &rest[1..gt];
            rest = &rest[gt + 1..];
            if let Some(name) = tag.strip_prefix('/') {
                out.push(Token::End(local(name.trim()).to_string()));
            } else {
                let empty = tag.ends_with('/');
                let tag = tag.trim_end_matches('/');
                let name = local(tag.split_whitespace().next().unwrap_or("")).to_string();
                out.push(Token::Start(name.clone()));
                if empty {
                    out.push(Token::End(name));
                }
            }
        }
    }
    out
}

fn push_text(out: &mut Vec<Token>, raw: &str) {
    if !raw.trim().is_empty() {
        out.push(Token::Text(unescape(raw)));
    }
}

/// Splits a document into the elements named `item`, each as a list of
/// (child element name, text) pairs found anywhere inside it.
/// Elements that hold no text appear with an empty string, which is how a
/// WebDAV `<collection/>` is detected.
pub fn records(doc: &str, item: &str) -> Vec<Vec<(String, String)>> {
    let mut all = Vec::new();
    let mut current: Option<Vec<(String, String)>> = None;
    let mut open: Vec<String> = Vec::new();
    for t in tokens(doc) {
        match t {
            Token::Start(name) => {
                if name == item {
                    current = Some(Vec::new());
                    open.clear();
                } else if let Some(c) = current.as_mut() {
                    c.push((name.clone(), String::new()));
                    open.push(name);
                }
            }
            Token::End(name) => {
                if name == item {
                    if let Some(c) = current.take() {
                        all.push(c);
                    }
                } else {
                    open.pop();
                }
            }
            Token::Text(text) => {
                if let (Some(c), Some(name)) = (current.as_mut(), open.last()) {
                    if let Some(slot) = c.iter_mut().rev().find(|(n, _)| n == name) {
                        slot.1.push_str(&text);
                    }
                }
            }
        }
    }
    all
}

/// The text of the first element named `name` in a whole document.
pub fn first(doc: &str, name: &str) -> Option<String> {
    let toks = tokens(doc);
    let i = toks.iter().position(|t| matches!(t, Token::Start(n) if n == name))?;
    match toks.get(i + 1) {
        Some(Token::Text(t)) => Some(t.clone()),
        _ => Some(String::new()),
    }
}

pub fn get<'a>(record: &'a [(String, String)], name: &str) -> Option<&'a str> {
    record.iter().find(|(n, _)| n == name).map(|(_, v)| v.as_str())
}

pub fn has(record: &[(String, String)], name: &str) -> bool {
    record.iter().any(|(n, _)| n == name)
}

pub fn escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_propfind() {
        let doc = r#"<?xml version="1.0"?>
<D:multistatus xmlns:D="DAV:"><D:response><D:href>/dav/a%20b/</D:href><D:propstat><D:prop>
<D:resourcetype><D:collection/></D:resourcetype><lp1:getlastmodified>Sat, 19 Dec 2026 10:00:00 GMT</lp1:getlastmodified>
</D:prop></D:propstat></D:response><D:response><D:href>/dav/a%20b/x&amp;y.txt</D:href><D:propstat><D:prop>
<D:resourcetype/><D:getcontentlength>12</D:getcontentlength></D:prop></D:propstat></D:response></D:multistatus>"#;
        let r = records(doc, "response");
        assert_eq!(r.len(), 2);
        assert!(has(&r[0], "collection"));
        assert!(!has(&r[1], "collection"));
        assert_eq!(get(&r[1], "href"), Some("/dav/a%20b/x&y.txt"));
        assert_eq!(get(&r[1], "getcontentlength"), Some("12"));
    }

    #[test]
    fn reads_s3_error() {
        let doc = "<Error><Code>NoSuchBucket</Code><Message>The bucket &lt;x&gt; does not exist</Message></Error>";
        assert_eq!(first(doc, "Code").as_deref(), Some("NoSuchBucket"));
        assert_eq!(first(doc, "Message").as_deref(), Some("The bucket <x> does not exist"));
    }

    proptest::proptest! {
        #![proptest_config(proptest::prelude::ProptestConfig { cases: 3000, failure_persistence: None, ..Default::default() })]

        #[test]
        fn survives_any_document(doc in "(<|>|/|&|;|#|x|-|!|\\[|\\]|\\?|CDATA|item|D:|é| |[a-z0-9]){0,60}", junk in proptest::prelude::any::<String>()) {
            for d in [&doc, &junk] {
                tokens(d);
                records(d, "item");
                first(d, "item");
                unescape(d);
            }
        }

        #[test]
        fn text_survives_the_trip(s in proptest::prelude::any::<String>()) {
            proptest::prop_assert_eq!(unescape(&escape(&s)), s);
        }
    }

    #[test]
    fn never_expands_entities_a_server_defines() {
        let bomb = r#"<!DOCTYPE x [<!ENTITY a "aaaa"><!ENTITY b SYSTEM "file:///etc/passwd">]><Key>&a;&b;</Key>"#;
        assert_eq!(first(bomb, "Key").as_deref(), Some("&a;&b;"));
    }
}
