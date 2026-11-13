pragma circom 2.2.3;

// Tag values reach witness computations: tagged outputs set by components, read by consumers.
template Pack(n) {
    signal input {binary} b[n];
    signal output {maxbit} v;
    v.maxbit = n;
    var acc = 0;
    for (var i = 0; i < n; i++) {
        acc += b[i] * 2 ** i;
    }
    v <== acc;
}

template Scale() {
    signal input {maxbit} x;
    signal output y;
    signal output z;
    y <-- x * x.maxbit + (x >> (x.maxbit - 2));
    z <== x * x;
}

template Main() {
    signal input raw[5];
    signal output y;
    signal output z;
    signal output v;
    signal {binary} bits[5];
    for (var i = 0; i < 5; i++) {
        raw[i] * (raw[i] - 1) === 0;
        bits[i] <== raw[i];
    }
    component pack = Pack(5);
    pack.b <== bits;
    component scale = Scale();
    scale.x <== pack.v;
    y <== scale.y;
    z <== scale.z;
    v <== pack.v;
}

component main = Main();
