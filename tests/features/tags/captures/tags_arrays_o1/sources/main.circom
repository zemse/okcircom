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

// Tagged arrays: element-wise outputs, inline arrays, component arrays and array template arguments.
template Two() {
    signal input {maxbit} a;
    signal input {maxbit} b;
    signal output {maxbit} out[2];
    out[0] <== a;
    out[1] <== b;
}

template Bits() {
    signal input {binary} in[2];
    signal output out;
    out <== in[0] + 2 * in[1];
}

template Scale(v) {
    signal input {maxbit} in;
    signal output o;
    o <== in * v[0] + v[1] * in.maxbit;
}

template Main() {
    signal input x;
    signal output o;
    component s1 = Src(3);
    component s2 = Src(3);
    s1.a <== x;
    s2.a <== x;
    component t = Two();
    t.a <== s1.o;
    t.b <== s2.o;
    component z1 = IsZero();
    component z2 = IsZero();
    z1.in <== x;
    z2.in <== x + 1;
    component bits = Bits();
    bits.in <== [z1.out, z2.out];
    component b[3];
    for (var i = 0; i < 3; i++) {
        b[i] = Bound();
        b[i].in <== s1.o;
    }
    var w[2] = [3, 4];
    component sc = Scale(w);
    sc.in <== t.out[1];
    o <== t.out[0] * t.out.maxbit + bits.out + b[2].out * b[2].out.maxbit + sc.o;
}

component main = Main();
