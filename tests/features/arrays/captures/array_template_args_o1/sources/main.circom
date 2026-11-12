pragma circom 2.2.3;

// Array template arguments: from variables, inline arrays and parameters. Equal arguments share an
// instance; equal values in different shapes do not.
template Leaf(v) {
    signal input a;
    signal output b;
    b <== a * v[0][1] + v[0][0];
}

template Sized(n, w) {
    signal input x[n];
    signal output y;
    component l = Leaf([[w[0], w[1]], [w[2], n]]);
    l.a <== x[0];
    y <== l.b * x[n - 1];
}

template ArrayTemplateArgs() {
    signal input a[3];
    signal output o[3];
    var w[3] = [2, 3, 4];
    component s = Sized(3, w);
    component t = Sized(3, [2, 3, 4]);
    component f = Leaf([[1, 2], [3, 4]]);
    component g = Leaf([[1, 2, 3, 4]]);
    s.x <== a;
    t.x <== a;
    f.a <== a[0];
    g.a <== a[1];
    o[0] <== s.y + t.y;
    o[1] <== f.b;
    o[2] <== g.b;
}

component main = ArrayTemplateArgs();
