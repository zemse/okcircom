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

// Tags pass through nested components and aliasing intermediates.
template Inner() {
    signal input {maxbit} in;
    signal output {maxbit} out;
    out.maxbit = in.maxbit * 2;
    out <== in + in.maxbit;
}

template Middle() {
    signal input {maxbit} in;
    signal output {maxbit} out;
    component i = Inner();
    signal alias;
    alias <== in;
    i.in <== alias;
    out <== i.out;
}

template Main() {
    signal input x;
    signal output o;
    component s = Src(4);
    s.a <== x;
    component m = Middle();
    m.in <== s.o;
    o <== m.out * m.out.maxbit;
}

component main = Main();
