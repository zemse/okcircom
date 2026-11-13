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

// A variable stores a read in a loop body without braces, then is the source of a tagged input.
template Pick() {
    signal input {maxbit} in[2];
    signal output {maxbit} out;
    var v;
    for (var i = 0; i < 2; i++) v = in[i];
    component b = Bound();
    b.in <== v;
    out <== b.out;
}

template Main() {
    signal input x;
    signal output o;
    component s = Src(3);
    s.a <== x;
    component p = Pick();
    p.in[0] <== s.o;
    p.in[1] <== s.o;
    o <== p.out * p.out.maxbit;
}

component main = Main();
