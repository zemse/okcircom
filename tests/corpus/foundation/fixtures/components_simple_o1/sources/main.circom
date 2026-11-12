pragma circom 2.2.3;

template Scale(k) {
    signal input in;
    signal output out;
    out <== k * in;
}

template Pass() {
    signal input in;
    signal output out;
    out <== in;
}

template ComponentsSimple() {
    signal input x;
    signal output y;
    signal output z;
    component pass = Pass();
    component s3 = Scale(3);
    component s5 = Scale(5);
    pass.in <== x;
    s3.in <== pass.out;
    s5.in <== x;
    y <== s3.out * s5.out;
    z <== pass.out;
}

component main = ComponentsSimple();
