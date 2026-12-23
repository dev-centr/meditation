/// Dynamic soft-wrap cache keyed by `(wrapCols, docVersion)` for zero-stutter drag-resize.
module meditation.wrap_cache;

import std.algorithm : max, min;

struct VisualSlice
{
    size_t logicalLine;
    size_t byteStart;
    size_t byteEnd;
    bool isContinuation;
}

/// Computes and caches wrapped visual segments only for requested logical lines.
final class SoftWrapCache
{
    bool enabled;
    private size_t _wrapCols = 100;
    private ulong _docVersion;
    private VisualSlice[][size_t] _cache;

    void configure(bool on, size_t cols, ulong docVersion) @safe nothrow
    {
        cols = max(cast(size_t) 16, cols);
        if (on != enabled || cols != _wrapCols || docVersion != _docVersion)
        {
            enabled = on;
            _wrapCols = cols;
            _docVersion = docVersion;
            _cache = null;
        }
    }

    size_t wrapCols() const @safe @nogc pure nothrow
    {
        return _wrapCols;
    }

    /// Return wrapped slices for a single logical line (cached per resize/version).
    const(VisualSlice)[] slicesForLine(size_t logicalLine, string text) @safe
    {
        if (!enabled || text.length <= _wrapCols)
            return [VisualSlice(logicalLine, 0, text.length, false)];
        if (auto p = logicalLine in _cache)
            return *p;

        VisualSlice[] outSlices;
        size_t pos = 0;
        bool cont = false;
        while (pos < text.length)
        {
            const remaining = text.length - pos;
            if (remaining <= _wrapCols)
            {
                outSlices ~= VisualSlice(logicalLine, pos, text.length, cont);
                break;
            }
            size_t cut = pos + _wrapCols;
            // Prefer breaking on whitespace when within last 40% of wrap width.
            size_t space = cut;
            const size_t minBreak = pos + (_wrapCols * 6) / 10;
            while (space > minBreak && text[space - 1] != ' ' && text[space - 1] != '\t')
                space--;
            if (space > minBreak)
                cut = space;
            // Guard against splitting a UTF-8 continuation byte.
            while (cut > pos + 1 && cut < text.length && (text[cut] & 0xC0) == 0x80)
                cut--;
            outSlices ~= VisualSlice(logicalLine, pos, cut, cont);
            pos = cut;
            cont = true;
        }
        if (!outSlices.length)
            outSlices ~= VisualSlice(logicalLine, 0, 0, false);
        _cache[logicalLine] = outSlices;
        return outSlices;
    }
}

unittest
{
    auto wc = new SoftWrapCache();
    wc.configure(false, 20, 1);
    assert(wc.slicesForLine(0, "hello world this is a long line").length == 1);

    wc.configure(true, 18, 1);
    auto wrapped = wc.slicesForLine(0, "hello world this is a long line");
    assert(wrapped.length >= 2);
    assert(!wrapped[0].isContinuation);
    assert(wrapped[1].isContinuation);
    assert(wrapped[$ - 1].byteEnd == 31);
}
