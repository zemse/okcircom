pragma circom 2.2.3;

// Template parameters as expressions, reused instances and the main component with arguments.
template Scale(k, m) {
    signal input x;
    signal output y;
    y <== x * (k * m + 1);
}

template Top(n) {
    signal input a;
    signal output o;
    component s1 = Scale(n, 2);
    component s2 = Scale(n * 1, 1 + 1);
    component s3 = Scale(n + 1, n \ 2);
    s1.x <== a;
    s2.x <== s1.y;
    s3.x <== s2.y;
    o <== s3.y;
}

component main {public [a]} = Top(5);
