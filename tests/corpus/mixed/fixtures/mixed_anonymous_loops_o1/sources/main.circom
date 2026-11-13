pragma circom 2.2.3;

template Mul() {
    signal input y;
    signal input x;
    signal output o;
    o <== x * y;
}

template Pair(k) {
    signal input a;
    signal input b[2];
    signal output hi;
    signal output lo;
    hi <== a * b[0] + k;
    lo <== b[1] - a;
}

template T(n) {
    signal input a;
    signal input v[n];
    signal output o;
    signal output p[n];
    signal s[n][2];
    signal q[n];
    var acc = 0;
    var j = 0;
    while (j < n) {
        for (var i = 0; i < 2; i++) {
            s[j][i] <== Mul()(v[j], Mul()(a, i + j + 1));
        }
        if (j % 2 == 0) {
            (p[j], q[j]) <== Pair(j)(a, [v[j], s[j][0]]);
        } else {
            (p[j], _) <== Pair(j)(b <== [s[j][1], a], a <== v[j]);
            q[j] <== 0;
        }
        acc += s[j][0] + q[j];
        j++;
    }
    component last = Mul();
    last.x <== a;
    last.y <== Mul()(acc, a);
    o <== last.o;
}

component main = T(3);
