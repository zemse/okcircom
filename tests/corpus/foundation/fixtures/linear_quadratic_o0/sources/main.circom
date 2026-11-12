pragma circom 2.2.3;

template LinearQuadratic() {
    signal input a;
    signal input b;
    signal input c;
    signal output q[7];
    signal output l[5];
    q[0] <== a * b;
    q[1] <== (a + 1) * (b - 2);
    q[2] <== a * b + c;
    q[3] <== (2 * a) * (3 * b) - 5;
    q[4] <== c * a;
    a * b + 7 ==> q[5];
    q[6] <== (a - b) * (c + a + 4);
    a * c === b + q[0];
    l[0] <== a + b;
    l[1] <== 3 * a - 2 * b + 4;
    l[2] <== a / 3;
    l[3] <-- c * 5;
    l[3] === 5 * c;
    -a + 2 ==> l[4];
}

component main = LinearQuadratic();
