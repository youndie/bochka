package io.github.youndie.bochka.s3.xml

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

/**
 * The reader's own rules, as opposed to any one document's.
 *
 * Two of them are refusals and stay refusals — a `<!DOCTYPE>` and an unknown entity — and two used
 * to be refusals and are not: an element written `<Filter/>`, and a numeric character reference
 * (`&#34;`), which is how Go writes a quote and therefore how rclone sends a part's ETag (M-313).
 */
class XmlReaderTest {
    @Test
    fun `an empty element is a member with no content, not a malformed document`() {
        // Verbatim from botocore's own serializer, which is where this was measured rather than
        // guessed: `client.put_bucket_lifecycle_configuration(..., Filter={})` puts `<Filter />`
        // on the wire, and `Prefix: ''` puts `<Prefix />`. Both are the standard client writing
        // the only form it has for "an empty structure" and "an empty string".
        val body =
            "<LifecycleConfiguration><Rule><ID>rule1</ID><Filter /><Status>Enabled</Status></Rule>" +
                "</LifecycleConfiguration>"

        var id: String? = null
        var status: String? = null
        var sawFilter = false
        var filterChildren = 0
        val reader = XmlReader(body)
        reader.root("LifecycleConfiguration") { _ ->
            reader.children { field ->
                when (field) {
                    "ID" -> {
                        id = reader.textOf(field)
                    }

                    "Status" -> {
                        status = reader.textOf(field)
                    }

                    "Filter" -> {
                        sawFilter = true
                        reader.children { filterChildren++ }
                    }
                }
            }
        }

        // The element was reported, it had nothing in it, and everything after it was still read:
        // the earlier refusal lost the whole document over a member that carries no information.
        assertEquals("rule1", id)
        assertEquals("Enabled", status)
        assertEquals(true, sawFilter)
        assertEquals(0, filterChildren)
    }

    @Test
    fun `an empty element read as text is the empty string`() {
        val reader = XmlReader("<Filter><Prefix /><ObjectSizeGreaterThan>2000</ObjectSizeGreaterThan></Filter>")
        var prefix: String? = null
        var size: String? = null
        reader.root("Filter") { field ->
            when (field) {
                "Prefix" -> prefix = reader.textOf(field)
                "ObjectSizeGreaterThan" -> size = reader.textOf(field)
            }
        }

        // Not null and not absent: the empty prefix is a prefix, and it matches every key.
        assertEquals("", prefix)
        assertEquals("2000", size)
    }

    @Test
    fun `an empty element the handler ignores is stepped over rather than descended into`() {
        // The other half of the same flag: nobody reads `<Filter/>` here, so the walk has to drop
        // it by itself. Counting it as an opening tag would leave the walk one closing tag short
        // and swallow `<Status>` looking for it.
        val reader = XmlReader("<Rule><Filter /><Status>Enabled</Status></Rule>")
        var status: String? = null
        reader.root("Rule") { field ->
            if (field == "Status") status = reader.textOf(field)
        }

        assertEquals("Enabled", status)
    }

    /** The text of `<ETag>` written as [body], read the way a part's ETag is read. */
    private fun textOf(body: String): String {
        val reader = XmlReader("<P><ETag>$body</ETag></P>")
        var text: String? = null
        reader.root("P") { field -> text = reader.textOf(field) }
        return text!!
    }

    private fun refused(body: String) =
        assertFailsWith<XmlReader.MalformedXmlException>("$body must be refused") {
            XmlReader("<P><ETag>$body</ETag></P>").let { r -> r.root("P") { f -> r.textOf(f) } }
        }

    @Test
    fun `a decimal character reference is the character it names`() {
        // docs/spec/xml/xml-1.0-char-ref.txt, [66] CharRef, first branch: '&#' [0-9]+ ';'.
        // `&#34;` is how Go's encoding/xml writes a quote (docs/spec/xml/go-encoding-xml-complete.txt).
        assertEquals("\"abc\"", textOf("&#34;abc&#34;"))
        assertEquals("'", textOf("&#39;"))
        // Leading zeros are digits like any other in [0-9]+.
        assertEquals("\"", textOf("&#0000034;"))
    }

    @Test
    fun `a hexadecimal character reference is the character it names, in either case of digit`() {
        // [66] CharRef, second branch: '&#x' [0-9a-fA-F]+ ';'.
        assertEquals("\"", textOf("&#x22;"))
        assertEquals("tab\there\n", textOf("tab&#x9;here&#xA;"))
        assertEquals("é", textOf("&#xE9;"))
        assertEquals("é", textOf("&#xe9;"))
    }

    @Test
    fun `a reference beyond the basic plane becomes a surrogate pair, not a truncated char`() {
        // [2] Char includes [#x10000-#x10FFFF]; a Kotlin String holds it as two UTF-16 units.
        assertEquals("😀", textOf("&#x1F600;"))
        assertEquals("😀", textOf("&#128512;"))
        assertEquals("􏿿", textOf("&#x10FFFF;"))
    }

    @Test
    fun `a reference to something that is not a Char is refused`() {
        // Well-formedness constraint "Legal Character": the referenced character MUST match [2] Char.
        refused("&#0;")
        refused("&#x0;")
        refused("&#x1F;") // a control character other than tab, newline and carriage return
        refused("&#xD800;") // a lone surrogate: not a character, half of an encoding of one
        refused("&#xDFFF;")
        refused("&#xFFFE;")
        refused("&#x110000;") // past the last code point
        refused("&#99999999999999999999;") // and past what any integer holds
    }

    @Test
    fun `a reference that is not written the way the grammar writes it is refused`() {
        refused("&#34") // no `;` anywhere after it
        refused("&#;") // [0-9]+ needs one digit
        refused("&#x;")
        refused("&#X22;") // the grammar's `x` is lower case only
        refused("&#x2G;")
        refused("&#3a;") // a hex digit in a decimal reference
        refused("&# 34;")
        refused("&#٣٤;") // Arabic-Indic digits are digits to Character.digit, not to [0-9]
    }

    @Test
    fun `a doctype is still refused`() {
        // Unchanged and deliberately so: an empty element carries no information, a DOCTYPE is an
        // instruction to go and fetch something.
        assertFailsWith<XmlReader.MalformedXmlException> {
            XmlReader("<!DOCTYPE x><Delete></Delete>").root("Delete") { }
        }
    }
}
