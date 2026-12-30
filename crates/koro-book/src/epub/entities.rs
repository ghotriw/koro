//! The named character entities of XHTML 1.0, for documents whose DTD is not loaded: it belongs to an untrusted file.

use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::LazyLock;

/// `name:codepoint` pairs: the lat1, symbol and special sets. `quot`, `amp`, `lt` and `gt` belong to XML itself.
const TABLE: &str = "
    AElig:198 Aacute:193 Acirc:194 Agrave:192 Alpha:913 Aring:197 Atilde:195 Auml:196
    Beta:914 Ccedil:199 Chi:935 Dagger:8225 Delta:916 ETH:208 Eacute:201 Ecirc:202
    Egrave:200 Epsilon:917 Eta:919 Euml:203 Gamma:915 Iacute:205 Icirc:206 Igrave:204
    Iota:921 Iuml:207 Kappa:922 Lambda:923 Mu:924 Ntilde:209 Nu:925 OElig:338
    Oacute:211 Ocirc:212 Ograve:210 Omega:937 Omicron:927 Oslash:216 Otilde:213 Ouml:214
    Phi:934 Pi:928 Prime:8243 Psi:936 Rho:929 Scaron:352 Sigma:931 THORN:222
    Tau:932 Theta:920 Uacute:218 Ucirc:219 Ugrave:217 Upsilon:933 Uuml:220 Xi:926
    Yacute:221 Yuml:376 Zeta:918 aacute:225 acirc:226 acute:180 aelig:230 agrave:224
    alefsym:8501 alpha:945 and:8743 ang:8736 aring:229 asymp:8776 atilde:227 auml:228
    bdquo:8222 beta:946 brvbar:166 bull:8226 cap:8745 ccedil:231 cedil:184 cent:162
    chi:967 circ:710 clubs:9827 cong:8773 copy:169 crarr:8629 cup:8746 curren:164
    dArr:8659 dagger:8224 darr:8595 deg:176 delta:948 diams:9830 divide:247 eacute:233
    ecirc:234 egrave:232 empty:8709 emsp:8195 ensp:8194 epsilon:949 equiv:8801 eta:951
    eth:240 euml:235 euro:8364 exist:8707 fnof:402 forall:8704 frac12:189 frac14:188
    frac34:190 frasl:8260 gamma:947 ge:8805 hArr:8660 harr:8596 hearts:9829 hellip:8230
    iacute:237 icirc:238 iexcl:161 igrave:236 image:8465 infin:8734 int:8747 iota:953
    iquest:191 isin:8712 iuml:239 kappa:954 lArr:8656 lambda:955 lang:9001 laquo:171
    larr:8592 lceil:8968 ldquo:8220 le:8804 lfloor:8970 lowast:8727 loz:9674 lrm:8206
    lsaquo:8249 lsquo:8216 macr:175 mdash:8212 micro:181 middot:183 minus:8722 mu:956
    nabla:8711 nbsp:160 ndash:8211 ne:8800 ni:8715 not:172 notin:8713 nsub:8836
    ntilde:241 nu:957 oacute:243 ocirc:244 oelig:339 ograve:242 oline:8254 omega:969
    omicron:959 oplus:8853 or:8744 ordf:170 ordm:186 oslash:248 otilde:245 otimes:8855
    ouml:246 para:182 part:8706 permil:8240 perp:8869 phi:966 pi:960 piv:982
    plusmn:177 pound:163 prime:8242 prod:8719 prop:8733 psi:968 rArr:8658 radic:8730
    rang:9002 raquo:187 rarr:8594 rceil:8969 rdquo:8221 real:8476 reg:174 rfloor:8971
    rho:961 rlm:8207 rsaquo:8250 rsquo:8217 sbquo:8218 scaron:353 sdot:8901 sect:167
    shy:173 sigma:963 sigmaf:962 sim:8764 spades:9824 sub:8834 sube:8838 sum:8721
    sup:8835 sup1:185 sup2:178 sup3:179 supe:8839 szlig:223 tau:964 there4:8756
    theta:952 thetasym:977 thinsp:8201 thorn:254 tilde:732 times:215 trade:8482 uArr:8657
    uacute:250 uarr:8593 ucirc:251 ugrave:249 uml:168 upsih:978 upsilon:965 uuml:252
    weierp:8472 xi:958 yacute:253 yen:165 yuml:255 zeta:950 zwj:8205 zwnj:8204
";

static CODEPOINTS: LazyLock<HashMap<&str, &str>> =
    LazyLock::new(|| TABLE.split_whitespace().filter_map(|pair| pair.split_once(':')).collect());

const XML: [&str; 5] = ["amp", "lt", "gt", "quot", "apos"];

#[derive(Debug, PartialEq, Eq)]
pub enum EntityError {
    /// The document declares entities of its own, which the importer does not support.
    Declared,
    /// A named reference that is neither one of XML nor of XHTML, and its offset.
    Unknown { name: String, offset: usize },
}

/// Rewrites `&name;` of the XHTML set as `&#N;`, outside comments, CDATA, processing instructions and the DOCTYPE. A name
/// that no set has is an error, so that no text can vanish.
pub fn expand(source: &str) -> Result<Cow<'_, str>, EntityError> {
    let start = prolog_end(source)?;
    let mut output = String::new();
    let mut copied = 0;
    let mut index = start;
    while let Some(found) = source[index..].find(['<', '&']) {
        index += found;
        let rest = &source[index..];
        if rest.starts_with('<') {
            let end = [("<!--", "-->"), ("<![CDATA[", "]]>"), ("<?", "?>")]
                .into_iter()
                .find(|(open, _)| rest.starts_with(open));
            index += end.map_or(1, |(_, close)| end_of(rest, close));
            continue;
        }
        let name = &rest[1..];
        let name = &name[..name.find(|c: char| !is_name(c)).unwrap_or(name.len())];
        let is_reference = name.starts_with(|c: char| is_name(c) && !matches!(c, '0'..='9' | '-' | '.'))
            && rest[1 + name.len()..].starts_with(';')
            && !XML.contains(&name);
        // Anything else is for the parser to judge.
        if !is_reference {
            index += 1;
            continue;
        }
        let Some(codepoint) = CODEPOINTS.get(name) else {
            return Err(EntityError::Unknown { name: name.into(), offset: index });
        };
        output.push_str(&source[copied..index]);
        output.push_str("&#");
        output.push_str(codepoint);
        output.push(';');
        index += name.len() + 2;
        copied = index;
    }
    if copied == 0 {
        return Ok(source.into());
    }
    output.push_str(&source[copied..]);
    Ok(output.into())
}

/// Puts the character for every reference to one. For text outside XML: what is no reference stays as it is.
pub fn decode(text: &str) -> String {
    let mut output = String::new();
    let mut rest = text;
    while let Some(found) = rest.find('&') {
        output.push_str(&rest[..found]);
        rest = &rest[found..];
        let name = &rest[1..];
        let (name, after) =
            name.split_at(name.find(|c: char| !c.is_ascii_alphanumeric() && c != '#').unwrap_or(name.len()));
        let reference = after.strip_prefix(';').and_then(|after| Some((character(name)?, after)));
        let (c, after) = reference.unwrap_or(('&', &rest[1..]));
        output.push(c);
        rest = after;
    }
    output + rest
}

fn character(name: &str) -> Option<char> {
    let codepoint = match name {
        "amp" => return Some('&'),
        "lt" => return Some('<'),
        "gt" => return Some('>'),
        "quot" => return Some('"'),
        "apos" => return Some('\''),
        _ => match name.strip_prefix('#') {
            Some(number) => match number.strip_prefix(['x', 'X']) {
                Some(hex) => u32::from_str_radix(hex, 16).ok()?,
                None => number.parse().ok()?,
            },
            None => CODEPOINTS.get(name)?.parse().ok()?,
        },
    };
    char::from_u32(codepoint).filter(|c| *c != '\0')
}

fn is_name(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '_' | ':' | '-' | '.') || !c.is_ascii()
}

/// The offset after `terminator`, or the end when it is missing.
fn end_of(text: &str, terminator: &str) -> usize {
    text.find(terminator).map_or(text.len(), |at| at + terminator.len())
}

/// Where the content begins: after the XML declaration, comments and the DOCTYPE, which must not declare entities.
fn prolog_end(source: &str) -> Result<usize, EntityError> {
    let mut index = 0;
    loop {
        let rest = &source[index..];
        index += if rest.starts_with("<?") {
            end_of(rest, "?>")
        } else if rest.starts_with("<!--") {
            end_of(rest, "-->")
        } else if rest.starts_with("<!DOCTYPE") {
            doctype_end(rest)?
        } else {
            let content = rest.trim_ascii_start();
            if content.len() == rest.len() {
                return Ok(index);
            }
            rest.len() - content.len()
        };
    }
}

fn doctype_end(text: &str) -> Result<usize, EntityError> {
    let mut quote = None;
    let mut in_subset = false;
    let mut index = "<!DOCTYPE".len();
    while let Some(c) = text[index..].chars().next() {
        let rest = &text[index..];
        match c {
            _ if quote == Some(c) => quote = None,
            _ if quote.is_some() => {}
            '<' if in_subset && rest.starts_with("<!--") => {
                index += end_of(rest, "-->");
                continue;
            }
            '<' if in_subset && rest.starts_with("<!ENTITY") => return Err(EntityError::Declared),
            '"' | '\'' => quote = Some(c),
            '[' => in_subset = true,
            ']' => in_subset = false,
            '>' if !in_subset => return Ok(index + 1),
            _ => {}
        }
        index += c.len_utf8();
    }
    Ok(text.len())
}
