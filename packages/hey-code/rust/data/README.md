`root-search.rules` is the CLDR 48 root search tailoring, used with macOS ICU's standard root data. This avoids Apple's additional locale search rules and ICU4X's unsupported tailored Hangul. Unicode's license is in `UNICODE-LICENSE`.

To regenerate the rules from the pinned upstream release, run from the repository root:

```sh
curl -fsSL https://raw.githubusercontent.com/unicode-org/cldr/release-48/common/collation/root.xml | node -e '
let xml="";
process.stdin.on("data", chunk => xml += chunk);
process.stdin.on("end", () => {
  const rules = xml.match(/<collation type="search">\s*<cr><!\[CDATA\[([\s\S]*?)\]\]><\/cr>/)[1].trim();
  require("fs").writeFileSync("packages/hey-code/rust/data/root-search.rules", "# Unicode CLDR 48 root search collation. See UNICODE-LICENSE.\n# Source: https://github.com/unicode-org/cldr/blob/release-48/common/collation/root.xml\n" + rules + "\n");
});'
```

Matching uses primary strength, shifted punctuation, normalization on, and case/numeric options off. Queries retain their UTF-16 window length before collation. macOS supplies the ICU engine and root data, so Unicode updates can change edge cases; keep the reference semantic tests when updating this file.
