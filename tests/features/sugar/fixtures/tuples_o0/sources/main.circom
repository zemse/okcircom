pragma circom 2.2.3;

// Multiple substitutions: signals, variables, nested tuples, right-pointing arrows and logs.
template Tuples() {
    signal input a;
    signal input b;
    signal input c;
    signal output x;
    signal output y;
    signal output z;
    signal output w;
    var (p, q) = (2, 3);
    (p, q) = (q, p + q);
    (x, y) <== (a * b + p, b * c);
    ((z, w), _) <== (a + c, (q * a, b));
    signal (s, t);
    (a * c, a - c) ==> (s, t);
    s * t === z + x;
    log((a, (b, c)), "tuple");
}

component main = Tuples();
