pragma circom 2.2.3;

// Nested buses, signal arrays inside buses and bus arrays, assigned whole and field by field.
bus Point() {
    signal y;
    signal x;
}

bus Segment() {
    Point start;
    signal w[2];
    Point end;
}

bus Path(n) {
    Segment parts[n];
    signal len;
}

template BusNested() {
    Segment input s;
    Path(2) output p;
    signal output total;
    p.parts[0] <== s;
    p.parts[1].start <== s.end;
    p.parts[1].end.x <== s.start.x + 1;
    p.parts[1].end.y <== s.start.y * s.start.x;
    p.parts[1].w[0] <== s.w[1];
    p.parts[1].w[1] <== 3;
    p.len <== s.w[0] * s.w[1];
    total <== p.len + p.parts[1].end.y;
}

component main = BusNested();
