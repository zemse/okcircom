pragma circom 2.2.3;

template IsZero() {
    signal input in;
    signal output {binary} out;
    signal inv;
    inv <-- in != 0 ? 1 / in : 0;
    out <== -in * inv + 1;
    in * out === 0;
}

template Src(n) {
    signal input a;
    signal output {maxbit} o;
    o.maxbit = n;
    o <== a + n;
}

template Bound() {
    signal input {maxbit} in;
    signal output {maxbit} out;
    out.maxbit = in.maxbit + 1;
    out <== in * in.maxbit;
}

// Valued tags: set from parameters, read across components, propagated to declared outputs.
template Bits2Num(n) {
    signal input {binary} in[n];
    signal output {maxbit} out;
    var lc = 0;
    var e = 1;
    for (var i = 0; i < n; i++) {
        lc += in[i] * e;
        e = e + e;
    }
    out.maxbit = n;
    lc ==> out;
}

template Forward() {
    signal input {maxbit} in;
    signal output {maxbit, binary} out;
    signal t;
    t <== in;
    out <== t;
}

template Main() {
    signal input a;
    signal input b;
    signal output o;
    signal output m;
    component z1 = IsZero();
    z1.in <== a;
    component z2 = IsZero();
    z2.in <== b;
    component bits = Bits2Num(2);
    bits.in[0] <== z1.out;
    bits.in[1] <== z2.out;
    component f = Forward();
    f.in <== bits.out;
    o <== f.out * bits.out.maxbit;
    m <== f.out.maxbit;
}

component main = Main();
