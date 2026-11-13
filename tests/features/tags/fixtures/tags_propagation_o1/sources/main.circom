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

// Tags flow from outputs through variables, intermediates and whole-array copies into tagged inputs.
template Bits() {
    signal input {binary} in[2];
    signal output out;
    out <== in[0] + 2 * in[1];
}

template Main() {
    signal input a[2];
    signal output o;
    component z[2];
    signal mid[2];
    for (var i = 0; i < 2; i++) {
        z[i] = IsZero();
        z[i].in <== a[i];
        var v = z[i].out;
        mid[i] <== v;
    }
    signal copy[2];
    copy <== mid;
    signal single;
    single <== copy[1];
    component b = Bits();
    b.in <== copy;
    component c = Bits();
    c.in[0] <== single;
    c.in[1] <== z[0].out;
    o <== b.out + c.out;
}

component main = Main();
