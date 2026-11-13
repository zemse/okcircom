pragma circom 2.2.3;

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

// Main creates components with tagged inputs in a loop and has no statement after it.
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
}

component main = Main();
