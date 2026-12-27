// Decode harness for `KilnCMS.SchemaExport.SwiftCompileTest`: compiled with the
// generated `full.graphql.swift`, it decodes a `PostCustomFields` result as the
// server returns it (every custom-field value kind), round-trips it and exits
// non-zero on the first mismatch.
import Foundation
let json = """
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
""".data(using: .utf8)!
let v = try JSONDecoder().decode(PostCustomFields.self, from: json)
precondition(v.rating == 4.5 && v.readTime == 7 && v.subtitle == nil)
if case .geolocation(let n, let g)? = v.`where`?.first { precondition(n == "where" && g.lat == 1.5 && g.zoom == 12 && g.label == nil) } else { fatalError("geo") }
if case .list(_, let items)? = v.dosages?.first, case .group(_, let f) = items[1], case .int(_, let n) = f[0] { precondition(n == 3) } else { fatalError("list") }
if case .list(_, let items)? = v.gallery?.first, case .media(_, let m) = items[0] { precondition(m.id == "u1" && m.variants[0].bytes == 99 && m.focal?.x == 0.5) } else { fatalError("media") }
if case .json(_, let value)? = v.extra?.first { precondition(value == nil) } else { fatalError("json") }
if case .reference(_, let ids)? = v.parent?.first { precondition(ids == ["a", "b"]) } else { fatalError("reference") }
precondition(v.synonyms == [])
if case .unknown(let t, _)? = v.specs?.first { precondition(t == "FutureValue") } else { fatalError("unknown") }
// A field the query left out (half of a split one) is nil.
precondition(v.office == nil)
// A value whose kind the fragment does not select has a type and a name only.
if case .group(_, let f)? = v.seo?.first {
    precondition(f == [.unknown(typename: "IntValue", name: "added_later"), .string(name: "title", value: "t")])
} else { fatalError("unselected kind in a group") }
if case .list(_, let items)? = v.sections?.first, case .flexibleItem(_, let id, let type, let settings, let f) = items[0] {
    precondition(id == "i1" && type == "hero" && settings.isEmpty)
    precondition(f == [.string(name: "headline", value: "h"), .unknown(typename: "MediaValue", name: "image"),
                       .unknown(typename: "ReferenceValue", name: "link"), .unknown(typename: "ListValue", name: "cols")])
} else { fatalError("flexible item") }
let data = try JSONEncoder().encode(v)
let back = try JSONDecoder().decode(PostCustomFields.self, from: data)
precondition(back == v)
precondition(PostCustomFields.fragment.hasPrefix("fragment PostCustomFields on Post {"))
print("swift ok")
