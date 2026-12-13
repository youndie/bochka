package io.github.youndie.bochka.s3.xml

/**
 * Reads the two request bodies S3 takes as XML: the batch delete and the multipart completion.
 *
 * Hand-rolled, and here that buys something a library would have to be configured out of: this
 * reader has **no** entity resolution, no DOCTYPE and no external references, because none of it is
 * implemented. A `<!DOCTYPE …>` is refused rather than skipped — an XML parser on an unauthenticated
 * request path is one of the few places where "we ignore what we do not understand" is a
 * vulnerability rather than a courtesy.
 *
 * The five predefined entities are recognised, and so is a numeric character reference (`&#34;`,
 * `&#x22;`). The reference used to be refused as "a syntax nobody sends", and the premise was wrong:
 * Go's `encoding/xml` writes a quote that way, so rclone sends every part's ETag in it and none of
 * its multipart uploads could be completed (M-313). A character reference is not an entity — it
 * names one character and resolves nothing — so accepting it opens nothing a DOCTYPE would.
 *
 * The reader is deliberately dumb about structure — it walks elements and hands out text — because
 * both documents are two levels deep. It is not a general parser and must not become one.
 */
public class XmlReader(
    private val text: String,
) {
    private var pos = 0

    /**
     * That the last tag read was `<x/>` — an empty element with no content.
     *
     * A flag rather than an extra return from [openTag], because whoever reads it is not whoever
     * opened the tag: [children] hands the name to a handler, and the handler is what takes the
     * element's content — through [textOf] or through a nested [children]. Both clear the flag; if
     * the handler did not touch the element, the loop clears it itself.
     */
    private var empty = false

    public class MalformedXmlException(
        message: String,
    ) : IllegalArgumentException(message)

    /**
     * Walks the direct children of the document root, calling [onElement] with each child's name.
     * The handler either consumes the element's content with [textOf] / [children] or ignores it,
     * in which case it is skipped whole — an unknown element is not an error, because S3 request
     * bodies grow members over time and refusing them would break clients that send newer ones.
     */
    public fun root(
        expected: String,
        onElement: (String) -> Unit,
    ) {
        skipProlog()
        val name = openTag() ?: throw MalformedXmlException("no root element")
        if (name != expected) throw MalformedXmlException("expected root <$expected>, got <$name>")
        children(onElement)
    }

    public fun children(onElement: (String) -> Unit) {
        // An element written `<Filter/>` has no children and no closing tag to walk to.
        if (empty) {
            empty = false
            return
        }
        while (true) {
            skipSpace()
            if (pos >= text.length) throw MalformedXmlException("unexpected end of document")
            if (text.startsWith("</", pos)) {
                closeTag()
                return
            }
            val name = openTag() ?: throw MalformedXmlException("expected an element at $pos")
            val wasEmpty = empty
            val before = pos
            onElement(name)
            // The handler did not consume the element: skip its content and its closing tag.
            // An empty element has neither, and its flag is dropped here when nobody read it.
            if (wasEmpty) {
                empty = false
            } else if (pos == before) {
                skipElementBody(name)
            }
        }
    }

    /** Text content of the element whose opening tag was just read, and its closing tag. */
    public fun textOf(name: String): String {
        // `<Prefix/>` is the empty string, and the empty string is a prefix: it means "every key".
        if (empty) {
            empty = false
            return ""
        }
        val start = pos
        val end = text.indexOf('<', start)
        if (end < 0) throw MalformedXmlException("unterminated <$name>")
        pos = end
        closeTag()
        return unescape(text.substring(start, end))
    }

    private fun skipElementBody(name: String) {
        var open = 1
        while (open > 0) {
            val next = text.indexOf('<', pos)
            if (next < 0) throw MalformedXmlException("unterminated <$name>")
            pos = next
            if (text.startsWith("</", pos)) {
                closeTag()
                open--
            } else {
                if (openTag() == null) throw MalformedXmlException("malformed markup in <$name>")
                // An empty element closes itself, so it does not deepen anything. Counting it as
                // an opening tag would leave this loop one closing tag short and eat the rest of
                // the document looking for it.
                if (empty) empty = false else open++
            }
        }
    }

    private fun skipProlog() {
        skipSpace()
        if (text.startsWith("<?", pos)) {
            val end = text.indexOf("?>", pos)
            if (end < 0) throw MalformedXmlException("unterminated declaration")
            pos = end + 2
            skipSpace()
        }
        if (text.startsWith("<!", pos)) {
            // Covers <!DOCTYPE and <!-- alike. Both are refused: the first is an attack surface,
            // the second has no business in a request body and allowing it means writing a scanner
            // for it.
            throw MalformedXmlException("declarations and comments are not accepted in a request body")
        }
    }

    /** Reads `<name>`; returns null if what is at [pos] is not an opening tag. */
    private fun openTag(): String? {
        if (pos >= text.length || text[pos] != '<' || text.startsWith("</", pos)) return null
        val end = text.indexOf('>', pos)
        if (end < 0) throw MalformedXmlException("unterminated tag at $pos")
        val raw = text.substring(pos + 1, end)
        // `<Filter/>` used to be refused here, and that was wrong rather than strict: botocore
        // writes an empty structure and an empty string that way, so `Filter {}` — "match every
        // object" — and `Prefix: ''` arrive as self-closing elements from the standard client.
        // A document nobody can write another way is not malformed. Nothing is skipped: the
        // element is reported, and its content is empty because it has none.
        empty = raw.endsWith("/")
        // Attributes are not read: no element in either document carries one that means anything,
        // and silently dropping an attribute we do not understand is better than pretending to
        // support it. The name is everything up to the first space — or up to the slash of an
        // empty element written without one, `<Filter/>`.
        val name = raw.substringBefore(' ').removeSuffix("/")
        if (name.isEmpty()) throw MalformedXmlException("empty element name at $pos")
        pos = end + 1
        return name
    }

    private fun closeTag() {
        val end = text.indexOf('>', pos)
        if (end < 0) throw MalformedXmlException("unterminated closing tag at $pos")
        pos = end + 1
    }

    private fun skipSpace() {
        while (pos < text.length && text[pos].isWhitespace()) pos++
    }

    private fun unescape(raw: String): String {
        if ('&' !in raw) return raw
        val out = StringBuilder(raw.length)
        var i = 0
        while (i < raw.length) {
            val c = raw[i]
            if (c != '&') {
                out.append(c)
                i++
                continue
            }
            val semi = raw.indexOf(';', i)
            if (semi < 0) throw MalformedXmlException("unterminated entity at $i")
            val entity = raw.substring(i + 1, semi)
            if (entity.startsWith('#')) {
                out.appendCodePoint(charRef(entity))
            } else {
                out.append(predefined(entity))
            }
            i = semi + 1
        }
        return out.toString()
    }

    private fun predefined(entity: String): Char =
        when (entity) {
            "amp" -> '&'
            "lt" -> '<'
            "gt" -> '>'
            "quot" -> '"'
            "apos" -> '\''
            else -> throw MalformedXmlException("unknown entity &$entity;")
        }

    /**
     * The code point a character reference names — `ref` is what stands between `&` and `;`.
     *
     * Grammar and constraint from `docs/spec/xml/xml-1.0-char-ref.txt`: `[66] CharRef` is `#` and
     * decimal digits, or `#x` (lower case only) and hex digits, at least one; the character it names
     * MUST match `[2] Char`. So `&#0;`, a lone surrogate and anything past U+10FFFF are refused —
     * a surrogate in particular, because appended to a `String` it is half of a character that
     * then fails to encode as UTF-8 somewhere far from here.
     */
    private fun charRef(ref: String): Int {
        val hex = ref.startsWith("#x")
        val digits = ref.substring(if (hex) 2 else 1)
        val radix = if (hex) 16 else 10
        // ASCII digits only: `Character.digit` also accepts Arabic-Indic and other script digits,
        // which the grammar's [0-9] does not.
        val wellFormed =
            digits.isNotEmpty() &&
                digits.all { c -> c in '0'..'9' || (hex && (c in 'a'..'f' || c in 'A'..'F')) }
        if (!wellFormed) throw MalformedXmlException("malformed character reference &$ref;")
        // Leading zeros are digits like any other; what is left decides whether it fits at all.
        val significant = digits.trimStart('0')
        val codePoint =
            when {
                significant.isEmpty() -> 0
                significant.length > 7 -> -1
                else -> significant.toInt(radix)
            }
        if (!isXmlChar(codePoint)) {
            throw MalformedXmlException("character reference &$ref; names no character XML allows")
        }
        return codePoint
    }

    private fun isXmlChar(c: Int): Boolean =
        c == 0x9 || c == 0xA || c == 0xD || c in 0x20..0xD7FF || c in 0xE000..0xFFFD || c in 0x10000..0x10FFFF
}
