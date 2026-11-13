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

template Bits() {
    signal input {binary} in[2];
    signal output out;
    out <== in[0] + 2 * in[1];
}

template Main() {
    signal input x;
    signal output o;
    component z = IsZero();
    z.in <== x;
    component b = Bits();
    b.in[0] <-- z.out;
    b.in[1] <== z.out;
    o <== b.out;
}

component main = Main();
