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

// Main's first statements belong to other lanes; the tags lane takes over its body at a later one.
template Main() {
    signal input x[2];
    component s[2];
    component c[2];
    for (var i = 0; i < 2; i++) {
        s[i] = Src(i + 2);
        s[i].a <== x[i];
        c[i] = Bound();
        c[i].in <== s[i].o;
    }
    signal output o;
    o <== c[0].out + c[1].out;
}

component main = Main();
