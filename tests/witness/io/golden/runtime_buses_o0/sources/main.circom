pragma circom 2.2.3;

// Bus outputs, whole-bus assignment between components and bus equality checks at run time.
bus Point() {
    signal x;
    signal y;
}

bus Segment() {
    Point() from;
    Point() to;
}

template Double() {
    input Point() p;
    output Point() q;
    q.x <== p.x * 2;
    q.y <-- p.y * p.y;
    q.y === p.y * p.y;
}

template Span() {
    input Point() a;
    input Point() b;
    output Segment() s;
    s.from <== a;
    s.to <== b;
}

template Main() {
    signal input a;
    signal input b;
    output Point() r;
    output Segment() seg;
    component d1 = Double();
    component d2 = Double();
    d1.p.x <== a;
    d1.p.y <== b;
    d2.p <== d1.q;
    r <== d2.q;
    component sp = Span();
    sp.a <== d1.q;
    sp.b <== d2.q;
    seg <== sp.s;
    Point() t;
    t.x <-- r.x;
    t.y <-- b * b * b * b;
    t === r;
}

component main = Main();
