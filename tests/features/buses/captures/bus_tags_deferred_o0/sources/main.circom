pragma circom 2.2.3;

// Components with tagged bus inputs run once every tagged input or bus field is assigned: fields assigned
// one by one around plain inputs, whole buses, a witness store, component arrays specialized by tag
// values and an anonymous component.
bus Range() {
    signal {max} lo;
    signal {max} hi;
}

bus Wrap() {
    Range() r;
    signal w[2];
}

bus Scaled(n) {
    signal {max} x[n];
}

template Inner(k) {
    signal input s;
    Wrap() input in;
    signal output o;
    var m = in.r.lo.max + in.r.hi.max * k;
    signal t <== in.r.lo * in.r.hi;
    o <== s * in.w[0] + in.w[1] * m + t;
}

template Sum(n) {
    Scaled(n) input {t} b;
    signal output o;
    var acc = b.t + b.x.max;
    for (var j = 0; j < n; j++) acc += b.x[j];
    o <== acc;
}

template Mul() {
    Range() input {strict} r;
    signal output o;
    o <== r.lo * r.hi + r.strict;
}

template BusTagsDeferred() {
    signal input x[5];
    signal output y[7];
    signal {max} a;
    a.max = 3;
    a <== x[0];
    signal {max} b;
    b.max = 7;
    b <== x[1];
    component i = Inner(2);
    i.s <== x[2];
    i.in.w[0] <== x[3];
    i.in.r.lo <== a;
    i.in.w[1] <== x[4];
    i.in.r.hi <== b;
    y[0] <== i.o;
    Range() rr;
    rr.lo <== a;
    rr.hi <== a;
    component j = Inner(2);
    j.in.r <== rr;
    j.in.w[0] <== x[3];
    j.s <== x[2];
    j.in.w[1] <== x[4];
    y[1] <== j.o;
    component k = Inner(2);
    k.in.r.lo <== a;
    k.s <== x[0];
    k.in.r.hi <== b;
    k.in.w[0] <-- x[3];
    k.in.w[1] <== x[4];
    y[2] <== k.o;
    component cs[3];
    Scaled(2) {t} b0;
    b0.t = 0;
    b0.x.max = 8;
    b0.x[0] <== x[0];
    b0.x[1] <== x[1];
    Scaled(2) {t} b1;
    b1.t = 1;
    b1.x.max = 8;
    b1.x[0] <== x[2];
    b1.x[1] <== x[3];
    for (var n = 0; n < 3; n++) {
        cs[n] = Sum(2);
        if (n % 2 == 0) {
            cs[n].b <== b0;
        } else {
            cs[n].b <== b1;
        }
        y[3 + n] <== cs[n].o;
    }
    Range() {strict} sr;
    sr.strict = 4;
    sr <== rr;
    y[6] <== Mul()(sr);
}

component main = BusTagsDeferred();
