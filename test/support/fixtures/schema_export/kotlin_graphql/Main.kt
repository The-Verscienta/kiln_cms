// Decode harness for `KilnCMS.SchemaExport.KotlinCompileTest`: compiled with the
// generated `full.graphql.kt` (package `kiln`), it decodes a `PostCustomFields`
// result as the server returns it (every custom-field value kind), round-trips
// it and exits non-zero on the first mismatch.
package kiln

import kotlin.system.exitProcess

fun check(ok: Boolean, what: String) {
    if (!ok) {
        println("FAIL $what")
        exitProcess(1)
    }
}

fun main() {
    val json = """
    {"rating": 4.5, "readTime": 7, "subtitle": null, "customPublishedAt": "2026-01-01T00:00:00Z",
     "where": [{"__typename":"GeolocationValue","name":"where","lat":1.5,"lng":2.5,"label":null,"zoom":12}],
     "dosages": [{"__typename":"ListValue","name":"dosages","items":[{"__typename":"StringValue","name":"x","asString":"a"},{"__typename":"GroupValue","name":"g","fields":[{"__typename":"IntValue","name":"n","asInt":3}]}]}],
     "gallery": [{"__typename":"ListValue","name":"gallery","items":[{"__typename":"MediaValue","name":"gallery","id":"u1","url":"http://x","alt":null,"width":10,"height":null,"mimeType":"image/png","focal":{"x":0.5,"y":0.5},"variants":[{"label":"t","width":1,"height":1,"format":"webp","url":"u","bytes":99,"cropped":false}]}]}],
     "extra": [{"__typename":"JsonValue","name":"extra","asJson":null}],
     "parent": [{"__typename":"ReferenceValue","name":"parent","ids":["a","b"]}],
     "synonyms": [],
     "specs": [{"__typename":"FutureValue","name":"zz"}],
     "seo": [{"__typename":"GroupValue","name":"seo","fields":[{"__typename":"IntValue","name":"added_later"},{"__typename":"StringValue","name":"title","asString":"t"}]}],
     "sections": [{"__typename":"ListValue","name":"sections","items":[{"__typename":"FlexibleItemValue","name":"sections","id":"i1","type":"hero","fields":[
       {"__typename":"StringValue","name":"headline","asString":"h"},{"__typename":"MediaValue","name":"image"},{"__typename":"ReferenceValue","name":"link"},{"__typename":"ListValue","name":"cols"}]}]}]}
    """
    // A plain `Json`: the serializer must not depend on `ignoreUnknownKeys`.
    val strict = kotlinx.serialization.json.Json
    val v = strict.decodeFromString(PostCustomFields.serializer(), json)
    check(v.rating == 4.5 && v.readTime == 7L && v.subtitle == null, "scalars")
    val geo = v.where.first() as? KilnCustomFieldValue.GeolocationValue
    check(geo != null && geo.name == "where" && geo.lat == 1.5 && geo.zoom == 12.0 && geo.label == null, "geolocation")
    val list = v.dosages.first() as? KilnCustomFieldValue.ListValue
    val group = list?.items?.get(1) as? KilnCustomFieldValue.GroupValue
    val n = group?.fields?.get(0) as? KilnCustomFieldValue.IntValue
    check(n != null && n.value == 3L, "list > group > int")
    val gallery = v.gallery.first() as? KilnCustomFieldValue.ListValue
    val media = gallery?.items?.get(0) as? KilnCustomFieldValue.MediaValue
    check(media != null && media.id == "u1" && media.variants[0].bytes == 99L && media.focal?.x == 0.5, "media")
    val nothing = v.extra.first() as? KilnCustomFieldValue.JsonValue
    check(nothing != null && nothing.value == null, "json")
    val reference = v.parent.first() as? KilnCustomFieldValue.ReferenceValue
    check(reference?.ids == listOf("a", "b"), "reference")
    val unknown = v.specs.first() as? KilnCustomFieldValue.Unknown
    check(unknown != null && unknown.typename == "FutureValue" && unknown.name == "zz", "unknown")
    // Read and empty, or left out by the query (half of a split one).
    check(v.synonyms.isEmpty() && v.office.isEmpty(), "empty lists")
    // A value whose kind the fragment does not select has a type and a name only.
    val seo = v.seo.first() as? KilnCustomFieldValue.GroupValue
    val later = seo?.fields?.get(0) as? KilnCustomFieldValue.Unknown
    check(later != null && later.typename == "IntValue" && later.name == "added_later", "unselected kind in a group")
    val sections = v.sections.first() as? KilnCustomFieldValue.ListValue
    val hero = sections?.items?.get(0) as? KilnCustomFieldValue.FlexibleItemValue
    check(hero != null && hero.type == "hero" && hero.settings.isEmpty(), "flexible item")
    val kinds = hero?.fields?.drop(1)?.map { (it as? KilnCustomFieldValue.Unknown)?.typename }
    check(kinds == listOf("MediaValue", "ReferenceValue", "ListValue"), "unselected kinds in an item")
    val back = strict.decodeFromString(PostCustomFields.serializer(), strict.encodeToString(PostCustomFields.serializer(), v))
    check(back == v, "round trip")
    check(PostCustomFields.FRAGMENT.startsWith("fragment PostCustomFields on Post {"), "fragment")
    println("kotlin ok")
}
