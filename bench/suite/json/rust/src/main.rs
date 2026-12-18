// Build JSON documents of 2,000 and 2,001 records, then parse it and write it back
// out 100 times. Prints the document's length and a checksum of the scores.
use serde_json::Value;

fn document(n: i64) -> String {
    let mut parts = Vec::with_capacity(n as usize);
    for i in 0..n {
        let tags = format!(r#"["t{}", "t{}", "t{}"]"#, i % 7, i % 11, i % 13);
        parts.push(format!(
            r#"{{"id": {}, "name": "user-{}", "active": {}, "score": {}.5, "tags": {}, "address": {{"city": "c{}", "zip": "{}"}}}}"#,
            i, i, i % 3 == 0, i * 7 % 1000, tags, i % 50, 10000 + i
        ));
    }
    format!("[{}]", parts.join(", "))
}

fn main() {
    // two documents, alternated, so no compiler can parse once and reuse it
    let docs = [document(2000), document(2001)];
    let mut total = 0.0;
    let mut size = 0;
    for round in 0..100 {
        let v: Value = serde_json::from_str(&docs[round % 2]).unwrap();
        for rec in v.as_array().unwrap() {
            total += rec["score"].as_f64().unwrap_or(0.0);
        }
        size = serde_json::to_string(&v).unwrap().len() + 0; // edit-here
    }
    println!("{} {:.1}", size, total);
}
