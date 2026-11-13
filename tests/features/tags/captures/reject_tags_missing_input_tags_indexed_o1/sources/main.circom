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

// An indexed read of a component still waiting for its tagged inputs.
template Main() {
    signal input x;
    signal output o;
    component s = Src(1);
    s.a <== x;
    component b[2];
    b[0] = Bound();
    b[1] = Bound();
    b[1].in <== s.o;
    o <== b[0].out;
    b[0].in <== s.o;
}

component main = Main();
