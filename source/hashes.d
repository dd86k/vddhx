/// Hashes and checksums of a document range, over std.digest.
///
/// Algorithms are typed by name, several at once ("md5 sha256"), and all run
/// in one pass over the bytes.
/// Authors: dd86k <dd@dax.moe>
module hashes;

import std.digest : Digest, LetterCase, Order, toHexString;
import std.digest.crc : CRC32Digest, CRC64ECMADigest, CRC64ISODigest;
import std.digest.md : MD5Digest;
import std.digest.ripemd : RIPEMD160Digest;
import std.digest.sha : SHA1Digest, SHA224Digest, SHA256Digest, SHA384Digest, SHA512Digest,
    SHA512_224Digest, SHA512_256Digest;
import std.uni : sicmp;

import search : SearchContext, search_read;

/// Hash algorithm.
struct Hash
{
    string name;  /// Typed name, lowercase: "sha256".
    string label; /// Shown name: "SHA-256".
    /// Printed most significant byte first, like CRC tools do.
    bool reversed;
    Digest function() make; /// New digest.
}

/// Algorithms, in list order. HashSet bits index this.
immutable Hash[] HASHES = [
    Hash("crc32",      "CRC-32",       true,  function Digest() => new CRC32Digest),
    Hash("crc64ecma",  "CRC-64/ECMA",  true,  function Digest() => new CRC64ECMADigest),
    Hash("crc64iso",   "CRC-64/ISO",   true,  function Digest() => new CRC64ISODigest),
    Hash("md5",        "MD5",          false, function Digest() => new MD5Digest),
    Hash("ripemd160",  "RIPEMD-160",   false, function Digest() => new RIPEMD160Digest),
    Hash("sha1",       "SHA-1",        false, function Digest() => new SHA1Digest),
    Hash("sha224",     "SHA-224",      false, function Digest() => new SHA224Digest),
    Hash("sha256",     "SHA-256",      false, function Digest() => new SHA256Digest),
    Hash("sha384",     "SHA-384",      false, function Digest() => new SHA384Digest),
    Hash("sha512",     "SHA-512",      false, function Digest() => new SHA512Digest),
    Hash("sha512-224", "SHA-512/224",  false, function Digest() => new SHA512_224Digest),
    Hash("sha512-256", "SHA-512/256",  false, function Digest() => new SHA512_256Digest),
];

/// One digest, as the hashes tab lists it.
struct HashResult
{
    uint run;      /// Run it came from, counting up per document.
    string label;  /// Algorithm label: "SHA-256".
    string range;  /// Range hashed, as text: "whole, 1024 bytes".
    string digest; /// Lowercase hex.
}

/// Algorithms picked, one bit per HASHES index.
alias HashSet = uint;

static assert(HASHES.length <= HashSet.sizeof * 8);

/// Index in HASHES of the algorithm named `name`, any case, or -1.
ptrdiff_t hash_find(const(char)[] name)
{
    foreach (size_t i, ref immutable Hash h; HASHES)
        if (sicmp(h.name, name) == 0)
            return i;
    return -1;
}

/// Algorithms named in `text`, separated by spaces or commas, into `set`.
/// Returns: null, or the first word that names none.
const(char)[] hash_parse(const(char)[] text, out HashSet set)
{
    size_t i;
    while (i < text.length)
    {
        if (text[i] == ' ' || text[i] == ',')
        {
            ++i;
            continue;
        }
        size_t start = i;
        while (i < text.length && text[i] != ' ' && text[i] != ',')
            ++i;
        const(char)[] word = text[start .. i];
        ptrdiff_t at = hash_find(word);
        if (at < 0)
            return word;
        set |= 1u << at;
    }
    return null;
}

/// Digests of `length` bytes at `at` for each algorithm in `set`, as lowercase
/// hex in HASHES order. Null if canceled.
string[] hash_range(HashSet set, long at, long length, ref SearchContext ctx)
{
    Digest[] digests;
    size_t[] which;
    foreach (size_t i; 0 .. HASHES.length)
    {
        if ((set & (1u << i)) == 0)
            continue;
        digests ~= HASHES[i].make();
        which ~= i;
    }

    bool done = search_read(at, at + length, (const(ubyte)[] bytes) {
        foreach (Digest d; digests)
            d.put(bytes);
    }, ctx);
    if (done == false)
        return null;

    string[] hex = new string[digests.length];
    foreach (size_t i, Digest d; digests)
    {
        ubyte[] raw = d.finish();
        hex[i] = HASHES[which[i]].reversed
            ? toHexString!(Order.decreasing, LetterCase.lower)(raw)
            : toHexString!(LetterCase.lower)(raw);
    }
    return hex;
}

unittest
{
    HashSet set;
    assert(hash_parse("MD5, sha256", set) is null);
    assert(set == (1u << hash_find("md5") | 1u << hash_find("sha256")));
    assert(hash_parse("md5 sha3", set) == "sha3");
    assert(hash_parse("  ", set) is null && set == 0);
    assert(hash_find("sha512-256") == HASHES.length - 1);
}

// Known digests of "abc", CRC-32 in the usual most significant first order.
unittest
{
    import ddhx.editor.dummy : DummyDocumentEditor;
    import search : search_context;

    SearchContext* ctx = search_context(new DummyDocumentEditor(cast(immutable(ubyte)[]) "xabcx"));
    HashSet set = 1u << hash_find("crc32") | 1u << hash_find("md5") | 1u << hash_find("sha256");
    string[] hex = hash_range(set, 1, 3, *ctx);
    assert(hex.length == 3);
    assert(hex[0] == "352441c2", hex[0]);
    assert(hex[1] == "900150983cd24fb0d6963f7d28e17f72", hex[1]);
    assert(hex[2] == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", hex[2]);

    shared bool stop = true;
    ctx.cancel = &stop;
    assert(hash_range(set, 0, 5, *ctx) is null);
}
