import Foundation

/// The named character entities of XHTML 1.0 (the lat1, symbol and special sets), for documents whose DTD the XML
/// parser does not load. `quot`, `amp`, `lt` and `gt` are predefined in XML and left out.
///
/// `XMLParser` drops a reference to an entity declared in the internal subset without substituting it, and
/// substituting it needs `shouldResolveExternalEntities`, which also loads external DTDs and entities from a file
/// that is untrusted. So the references are rewritten as numeric character references before parsing, and the
/// DOCTYPE is left exactly as written.
enum XHTMLEntities {
    /// `name:codepoint` pairs.
    private static let table = """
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
        """

    private static let codepoints: [String: String] = {
        var result: [String: String] = [:]
        for pair in table.split(whereSeparator: \.isWhitespace) {
            let parts = pair.split(separator: ":")
            if parts.count == 2 { result[String(parts[0])] = "&#\(parts[1]);" }
        }
        return result
    }()

    /// The document declares entities of its own. The parser would drop their text silently, so this is an error.
    struct DeclaresEntities: Error {}

    /// Rewrites `&name;` of the XHTML entity set as `&#N;` in the content, outside comments, CDATA and processing
    /// instructions. A document in a multi-byte encoding (UTF-16) is returned unchanged. An unknown name stays and
    /// fails in the parser, with the file's path.
    static func expand(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        if bytes.prefix(4).contains(0) || bytes.starts(with: [0xFE, 0xFF]) || bytes.starts(with: [0xFF, 0xFE]) {
            return data
        }
        func has(_ text: String, at position: Int) -> Bool {
            let pattern = Array(text.utf8)
            return position + pattern.count <= bytes.count
                && bytes[position..<position + pattern.count].elementsEqual(pattern)
        }
        /// The position after `terminator`, or the end when it is missing.
        func end(of terminator: String, from start: Int) -> Int {
            var position = start
            while position < bytes.count, !has(terminator, at: position) { position += 1 }
            return min(bytes.count, position + terminator.utf8.count)
        }

        var index = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        var output = Array(bytes[..<index])
        // The prolog, and the DOCTYPE with what it declares, are copied as they are.
        while index < bytes.count {
            if has("<?", at: index) {
                let next = end(of: "?>", from: index)
                output += bytes[index..<next]
                index = next
            } else if has("<!--", at: index) {
                let next = end(of: "-->", from: index)
                output += bytes[index..<next]
                index = next
            } else if has("<!DOCTYPE", at: index) {
                var position = index + 9
                var quote: UInt8?
                var inSubset = false
                while position < bytes.count {
                    let byte = bytes[position]
                    if let open = quote {
                        if byte == open { quote = nil }
                    } else if byte == 0x22 || byte == 0x27 {
                        quote = byte
                    } else if inSubset && has("<!--", at: position) {
                        position = end(of: "-->", from: position) - 1
                    } else if inSubset && has("<!ENTITY", at: position) {
                        throw DeclaresEntities()
                    } else if byte == 0x5B {
                        inSubset = true
                    } else if byte == 0x5D {
                        inSubset = false
                    } else if byte == 0x3E && !inSubset {
                        break
                    }
                    position += 1
                }
                let next = min(bytes.count, position + 1)
                output += bytes[index..<next]
                index = next
            } else if [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
                output.append(bytes[index])
                index += 1
            } else {
                break
            }
        }

        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x3C, has("<!--", at: index) || has("<![CDATA[", at: index) || has("<?", at: index) {
                let terminator = has("<!--", at: index) ? "-->" : (has("<?", at: index) ? "?>" : "]]>")
                let next = end(of: terminator, from: index)
                output += bytes[index..<next]
                index = next
            } else if byte == 0x26 {
                var close = index + 1
                while close < bytes.count, close - index <= 10, bytes[close] != 0x3B, bytes[close] != 0x26,
                    bytes[close] != 0x3C
                {
                    close += 1
                }
                if close < bytes.count, bytes[close] == 0x3B,
                    let replacement = codepoints[String(decoding: bytes[(index + 1)..<close], as: UTF8.self)]
                {
                    output += Array(replacement.utf8)
                    index = close + 1
                } else {
                    output.append(byte)
                    index += 1
                }
            } else {
                output.append(byte)
                index += 1
            }
        }
        return Data(output)
    }
}
