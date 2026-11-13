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

// One instance per template, parameters and input tag values, whatever the creation order.
template Deep() {
    signal input {maxbit} in;
    signal output {maxbit} out;
    component b = Bound();
    b.in <== in;
    out <== b.out;
}

template Main() {
    signal input x;
    signal output y;
    signal output z;
    component s1 = Src(3);
    component s2 = Src(5);
    component s3 = Src(3);
    s1.a <== x;
    s2.a <== x;
    s3.a <== x * x;
    component b1 = Bound();
    component b2 = Bound();
    component b3 = Bound();
    b2.in <== s2.o;
    b3.in <== s3.o;
    b1.in <== s1.o;
    component d1 = Deep();
    component d2 = Deep();
    d1.in <== s1.o;
    d2.in <== s2.o;
    y <== b1.out * b2.out.maxbit + d1.out;
    z <== b3.out + b2.out + d2.out * d2.out.maxbit;
}

component main = Main();
